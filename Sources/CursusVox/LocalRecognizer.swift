import AVFoundation
import CursusCore
import Speech

// The tap and the consumer run on different threads. Only the counters and
// continuation are shared. PCM leases stay attached to SDK-retained buffers.
final class DictationStream: AsyncSequence, @unchecked Sendable {
    typealias Element = AnalyzerInput
    struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate let owner: DictationStream
        fileprivate var iterator: AsyncStream<AnalyzerInput>.Iterator
        mutating func next() async -> AnalyzerInput? {
            let input = await iterator.next()
            owner.consumed(input)
            return input
        }
    }
    private let lock = NSLock()
    private let leases = HeldLeases()
    private let stream: AsyncStream<AnalyzerInput>
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var accepted = 0
    private var read = 0
    private var loudness = Loudness()
    var heard: (loudness: Loudness, frames: Int) { lock.withLock { (loudness, read) } }
    private var ended = false
    private var dropped = false

    init(limit: Int = LivePreview.queueLimit) {
        let pair = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(limit))
        stream = pair.stream
        continuation = pair.continuation
    }
    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(owner: self, iterator: stream.makeAsyncIterator())
    }
    func append(_ buffer: AVAudioPCMBuffer, _ lease: AudioLease) {
        lock.withLock {
            guard let continuation, !dropped else { return }
            let frames = Int(buffer.frameLength)
            leases.add(lease, buffer: buffer)
            if case .enqueued = continuation.yield(AnalyzerInput(buffer: buffer)) {
                accepted += frames
            } else { dropped = true }
        }
    }
    // Mirror the accurate reader's immutable, leased AnalyzerInput. No
    // extra work on the audio tap, copy of the PCM, or second frame ledger.
    private var preview: AsyncStream<AnalyzerInput>.Continuation?
    private var onDrop: (@MainActor @Sendable () -> Void)?
    func mirror(limit: Int, dropped: @escaping @MainActor @Sendable () -> Void) -> AsyncStream<AnalyzerInput> {
        let pair = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(limit))
        lock.withLock {
            preview = pair.continuation
            onDrop = dropped
        }
        return pair.stream
    }
    func stopMirroring() {
        let old = lock.withLock {
            defer { preview = nil; onDrop = nil }
            return preview
        }
        old?.finish()
    }
    private func consumed(_ input: AnalyzerInput?) {
        let sink = lock.withLock {
            if let input {
                // Each read of `buffer` can be a new object that owns these samples.
                let buffer = input.buffer
                withExtendedLifetime(buffer) {
                    let frames = Int(buffer.frameLength)
                    read += frames
                    if let samples = buffer.int16ChannelData {
                        loudness.add(UnsafeBufferPointer(start: samples[0], count: frames))
                    }
                }
            } else { ended = true }
            return preview
        }
        guard let sink else { return }
        guard let input else { stopMirroring(); return }
        if case .dropped = sink.yield(input) {
            let notify = lock.withLock { onDrop }
            stopMirroring()
            Task { @MainActor in notify?() }
        }
    }
    func finish() {
        lock.withLock { continuation?.finish(); continuation = nil }
    }
    func covers(_ frames: Int) -> Bool {
        lock.withLock { !dropped && accepted == frames && frames > 0 }
    }
    func drained(_ frames: Int) -> Bool {
        lock.withLock { ended && read == frames && accepted == frames && !dropped }
    }
}

@MainActor protocol LocalRecognizer: AnyObject {
    var language: String? { get }
    var previewLocale: Locale? { get }
    func prepare() async throws
    func start(_ audio: DictationStream, report: @escaping @MainActor (String, Bool) -> Void) async throws
    func finish() async throws -> String
    func transcribe(_ batch: AudioBatch) async throws -> String
    func cancel() async
}

extension LocalRecognizer {
    var previewLocale: Locale? { nil }
    // A task group would still wait for a stalled SDK child after cancellation.
    // Close the reply channel instead. The batch path retires the old analyzer.
    func liveResult(within limit: Duration) async -> String? {
        let (stream, reply) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let result = Task {
            defer { reply.finish() }
            guard !Task.isCancelled, let text = try? await finish() else { return }
            reply.yield(text)
        }
        let timeout = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            reply.finish()
        }
        defer { timeout.cancel(); result.cancel() }
        for await text in stream { return text }
        return nil
    }
}

// Results can replace only part of a tentative phrase. Keep both uncovered
// ends, but never guess which words belong to a fragment of the old phrase.
struct DictationTranscript {
    private struct Piece {
        let start: CMTime
        let end: CMTime
        let words: String?
        var prefixOnly = false

        func isExactReissue(_ final: String, in range: CMTimeRange) -> Bool {
            // Bound the unmatched edges of the observed 16 kHz transcriber
            // results. Never bridge a pause or infer words from a time gap.
            guard prefixOnly, let words, range.start >= start, range.end <= end,
                  range.start > start || range.end < end,
                  range.start - start <= CMTime(value: 15, timescale: 100),
                  end - start - range.duration <= CMTime(value: 1, timescale: 1),
                  range.duration >= CMTimeMultiplyByRatio(end - start, multiplier: 3, divisor: 4),
                  words.utf8.elementsEqual(final.utf8) else { return false }
            let tokens = words.lowercased().split { !$0.isLetter && !$0.isNumber }
            return tokens.count >= 2 && Set(tokens).count == tokens.count
        }
    }
    private static let pendingLimit = 1024
    private var text = ""
    private var pending: [Piece] = []
    private var through = CMTime.zero
    enum Failure { case invalidRange, skippedInterval, limit, unfinished, noWords }
    private var invalid: Failure?
    var completionFailure: Failure? {
        if let invalid { return invalid }
        if !pending.isEmpty { return .unfinished }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .noWords : nil
    }

    mutating func receive(_ words: String, range: CMTimeRange, final: Bool,
                          finalizedThrough time: CMTime, report: (String, Bool) -> Void) {
        // An unusable run can still show live words until the user releases.
        guard invalid == nil, range.isValid, range.start.isNumeric, range.end.isNumeric,
              range.start >= through, range.end > range.start else {
            invalid = invalid ?? .invalidRange
            report(words, final)
            return
        }
        // Only a single growing hypothesis can prove that a shorter final
        // accounts for every word. A split, revision or missing edge breaks
        // that chain, even if the last guess happens to match again.
        let prefixOnly: Bool
        if pending.isEmpty {
            prefixOnly = true
        } else if pending.count == 1, let old = pending.first, old.prefixOnly,
                  old.start == range.start, old.end <= range.end, let guess = old.words {
            prefixOnly = words.utf8.starts(with: guess.utf8)
        } else {
            prefixOnly = false
        }
        if final, pending.count == 1, let old = pending.first,
           old.isExactReissue(words, in: range) {
            pending.removeAll(keepingCapacity: true)
        }
        var updated: [Piece] = []
        for old in pending {
            if old.end <= range.start || old.start >= range.end {
                updated.append(old)
                continue
            }
            if old.start < range.start {
                updated.append(Piece(start: old.start, end: range.start, words: nil))
            }
            if old.end > range.end {
                updated.append(Piece(start: range.end, end: old.end, words: nil))
            }
        }
        updated.append(Piece(start: range.start, end: range.end, words: words, prefixOnly: prefixOnly))
        updated.sort { $0.start < $1.start }

        // Apple documents that a prior, unchanged result wholly before
        // resultsFinalizationTime is final even if it is never reissued.
        if time.isNumeric || time == .positiveInfinity { through = max(through, time) }
        if final { through = max(through, range.end) }
        pending.removeAll(keepingCapacity: true)
        var bytes = text.utf8.count
        for piece in updated {
            if let segment = piece.words { bytes += segment.utf8.count }
            if bytes > Policy.textLimit || pending.count >= Self.pendingLimit {
                invalid = .limit
                pending.removeAll()
                break
            }
            guard piece.end <= through else {
                pending.append(piece)
                continue
            }
            guard let segment = piece.words else {
                // A skipped interval is now behind the finalization boundary.
                invalid = .skippedInterval
                continue
            }
            let separator = text.isEmpty || segment.isEmpty ? "" : " "
            bytes += separator.utf8.count
            if bytes > Policy.textLimit { invalid = .limit; break }
            text += separator + segment
            if piece.end <= range.start { report(segment, true) }
        }
        report(words, final)
    }

    func complete() throws -> String {
        guard completionFailure == nil else { throw AudioFailure.empty }
        return text
    }
}

@MainActor final class AppleRecognizer: LocalRecognizer {
    // The full-pass fallback may replace the live module. Report the
    // recogniser that produced the final text, never a later Settings choice.
    var language: String? { module.selectedLocales.first?.identifier }
    var previewLocale: Locale? { volatileResults ? module.selectedLocales.first : nil }
    private var module: SpeechTranscriber
    private var analyzer: SpeechAnalyzer
    private var format: AVAudioFormat?
    private var results: Task<String, Error>?
    private var finishing = false
    private(set) var transcriptFailure: DictationTranscript.Failure?
    private let volatileResults: Bool

    init(_ module: SpeechTranscriber, volatileResults: Bool = false) {
        self.volatileResults = volatileResults
        self.module = module
        analyzer = SpeechAnalyzer(modules: [module])
    }
    func prepare() async throws {
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw AudioFailure.format
        }
        try Task.checkCancellation()
        self.format = format
        try await analyzer.prepareToAnalyze(in: format)
    }
    func start(_ audio: DictationStream, report: @escaping @MainActor (String, Bool) -> Void) async throws {
        guard let format, format.commonFormat == .pcmFormatInt16,
              format.channelCount == 1, format.sampleRate == 16_000 else { throw AudioFailure.format }
        results = Task { [weak self, module] in
            var transcript = DictationTranscript()
            var coverage = LiveCoverage()
            for try await result in module.results {
                try Task.checkCancellation()
                let words = String(result.text.characters)
                coverage.receive(words, range: result.range, final: result.isFinal)
                transcript.receive(words, range: result.range, final: result.isFinal,
                                   finalizedThrough: result.resultsFinalizationTime, report: report)
            }
            guard self?.finishing == true else { throw AudioFailure.conversion }
            do { return try transcript.complete() }
            catch {
                let failure = transcript.completionFailure
                let heard = audio.heard
                if failure == .unfinished || failure == .skippedInterval,
                   let text = coverage.text(heard.loudness, frames: heard.frames) { return text }
                self?.transcriptFailure = failure
                throw error
            }
        }
        try await analyzer.start(inputSequence: audio)
    }
    func finish() async throws -> String {
        guard let results else { throw AudioFailure.empty }
        finishing = true
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await results.value
    }
    func transcribe(_ batch: AudioBatch) async throws -> String {
        if results != nil || volatileResults {
            // A failed or partial analyzer cannot be reused for a new input.
            guard let locale = module.selectedLocales.first else { throw AudioFailure.format }
            await cancel()
            try Task.checkCancellation()
            module = SpeechTranscriber(locale: locale, preset: .transcription)
            analyzer = SpeechAnalyzer(modules: [module])
            try await prepare()
        }
        guard let format else { throw AudioFailure.format }
        return try await BatchSpeechRecognition.transcribe(batch, analyzer: analyzer, transcriber: module, format: format)
    }
    func cancel() async {
        results?.cancel()
        await analyzer.cancelAndFinishNow()
        results = nil
    }
}

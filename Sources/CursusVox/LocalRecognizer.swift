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
    private func consumed(_ input: AnalyzerInput?) {
        lock.withLock {
            if let input { read += Int(input.buffer.frameLength) }
            else { ended = true }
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
    func prepare() async throws
    func start(_ audio: DictationStream, report: @escaping @MainActor (String, Bool) -> Void) async throws
    func finish() async throws -> String
    func transcribe(_ batch: AudioBatch) async throws -> String
    func cancel() async
}

// Never promote a volatile hypothesis or use the truncated display string.
struct DictationTranscript {
    private var text = ""
    private var pending: CMTimeRange?
    mutating func receive(_ segment: String, range: CMTimeRange, final: Bool) throws {
        guard range.isValid, range.start.isNumeric, range.end.isNumeric else { throw AudioFailure.conversion }
        // Apple may finalize an unchanged volatile result without publishing
        // it again. A later, unrelated final must not hide a missing phrase.
        if !final {
            pending = pending.map { CMTimeRangeGetUnion($0, otherRange: range) } ?? range
            return
        }
        if let pending {
            guard range.start <= pending.start, range.end >= pending.end else { throw AudioFailure.conversion }
            self.pending = nil
        }
        let separator = text.isEmpty || segment.isEmpty ? "" : " "
        guard segment.utf8.count + separator.utf8.count <= Policy.textLimit - text.utf8.count else {
            throw AudioFailure.limit
        }
        text += separator + segment
    }
    func complete() throws -> String {
        guard pending == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AudioFailure.empty
        }
        return text
    }
}

@MainActor final class AppleRecognizer: LocalRecognizer {
    private var module: SpeechTranscriber
    private var analyzer: SpeechAnalyzer
    private var format: AVAudioFormat?
    private var results: Task<String, Error>?
    private var finishing = false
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
            for try await result in module.results {
                try Task.checkCancellation()
                let words = String(result.text.characters)
                try transcript.receive(words, range: result.range, final: result.isFinal)
                report(words, result.isFinal)
            }
            guard self?.finishing == true else { throw AudioFailure.conversion }
            return try transcript.complete()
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

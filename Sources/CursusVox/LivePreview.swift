import AVFoundation
import Speech
import ObjectiveC

// Words on screen while the user talks. Apple's on-device speech hears the same
// 16 kHz audio as the recording and its rough text is shown in the pill. The
// preview is never pasted, logged or kept: on release the selected engine's text
// replaces it. Without on-device speech (no permission or no installed model)
// there is simply no preview.
@MainActor class LivePreview {
    enum Unavailable: Equatable {
        case permission, localRecognizer(language: String), recognition
        var message: String {
            switch self {
            case .permission: "Live words need Speech Recognition access. Open Mercurius setup."
            case let .localRecognizer(language): "Live words need on-device speech for \(language). Final transcription can still work."
            case .recognition: "Live words stopped. Check Speech Recognition in Mercurius setup after recording."
            }
        }
    }
    private(set) var unavailable: Unavailable?
    private let authorization: () -> SFSpeechRecognizerAuthorizationStatus
    init(authorization: @escaping () -> SFSpeechRecognizerAuthorizationStatus = { SFSpeechRecognizer.authorizationStatus() }) {
        self.authorization = authorization
    }
    // Words the recogniser has settled on, and the words it may still change.
    private(set) var settled = ""
    private(set) var volatile = ""
    // Never concatenate two recognisers' guesses, even across a timeout.
    private var quick: String?
    private var accurate: String { [settled, volatile].filter { !$0.isEmpty }.joined(separator: " ") }
    var draftText: String { quick ?? accurate }
    var isPending: Bool { quick != nil || !volatile.isEmpty }

    // The largest observed accurate lag on the paced fixture was 4.5 s.
    // Allow one more 100 ms sample, then resume even if the reader stalls.
    var handoverLimit: Duration = .milliseconds(4600)
    private var handover: Task<Void, Never>?

    func showQuick(_ text: String?) {
        if let text, !text.allSatisfy(\.isWhitespace) {
            guard text != quick else { return }
            handover?.cancel(); handover = nil
            quick = text
            changed?()
        } else if quick != nil, handover == nil {
            if caughtUp { discardQuick(); return }
            handover = Task { [weak self, handoverLimit] in
                do { try await Task.sleep(for: handoverLimit) } catch { return }
                guard !Task.isCancelled else { return }
                self?.discardQuick()
            }
        }
    }

    var accurateAhead: Bool {
        guard let quick else { return false }
        // Compare raw words rather than punctuation or a new final flag.
        func words(_ text: String) -> Int {
            text.split(whereSeparator: \.isWhitespace).count { token in
                token.contains { $0.isLetter || $0.isNumber }
            }
        }
        let current = accurate
        // Scripts without spaces can still show a clear extension.
        if current.hasPrefix(quick),
           current.dropFirst(quick.count).contains(where: { $0.isLetter || $0.isNumber }) { return true }
        return words(current) > words(quick)
    }

    // Compare whole raw hypotheses during handover. The cleaned display
    // can shrink legitimately on a date correction or a take-back.
    private var caughtUp: Bool {
        guard let quick else { return true }
        let current = accurate
        guard !current.isEmpty else { return false }
        if quick.hasPrefix(current), quick != current,
           let next = quick.dropFirst(current.count).first, next.isLetter || next.isNumber { return false }
        return current.split(whereSeparator: \.isWhitespace).count >= quick.split(whereSeparator: \.isWhitespace).count
    }

    private func discardQuick() {
        handover?.cancel(); handover = nil
        quick = nil
        changed?()
    }
    var changed: (() -> Void)?
    var keyterms: () -> [String] = { [] }
    private(set) var localeIdentifier: String?
    private var session = 0
    private var input: PreviewInput?
    private var analyzer: SpeechAnalyzer?
    private var tasks: [Task<Void, Never>] = []
    // About a minute of speech; the pill shows only the tail anyway.
    static let characterLimit = 2000
    // About 20 s of audio while the recogniser starts (each chunk is ~21 ms, under 1 KB); later chunks are dropped.
    nonisolated static let queueLimit = 1000

    var isEmpty: Bool { quick == nil && settled.isEmpty && volatile.isEmpty }

    func report(_ text: String, final: Bool) {
        let words = text.trimmingCharacters(in: .whitespaces)
        if final {
            let joined = settled.isEmpty || words.isEmpty ? settled + words : settled + " " + words
            settled = String(joined.suffix(Self.characterLimit))
            volatile = ""
        } else {
            let next = String(words.suffix(Self.characterLimit))
            guard !volatile.utf8.elementsEqual(next.utf8) else { return }
            volatile = next
        }
        if quick == nil { changed?() }
        else if handover != nil, caughtUp { discardQuick() }
    }

    // Returns the audio tap at once so no opening words are missed; the
    // recogniser catches up on the buffered audio once it is ready.
    func begin() -> @Sendable (AVAudioPCMBuffer, AudioLease) -> Void {
        end()
        session += 1
        let id = session
        localeIdentifier = nil
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(Self.queueLimit))
        let input = PreviewInput(continuation)
        self.input = input
        let held = input.leases
        leases = held
        tasks.append(Task { [weak self] in await self?.run(stream, id: id) })
        return { input.append($0, lease: $1) }
    }
    private var leases: HeldLeases?

    @discardableResult func end() -> Task<Void, Never> {
        session += 1
        input?.finish(); input = nil
        let held = leases; leases = nil
        let ending = tasks; tasks = []
        ending.forEach { $0.cancel() }
        let analyzer = analyzer
        let released = Self.releaseLeases(held) {
            await analyzer?.cancelAndFinishNow()
            for task in ending { await task.value }
        }
        self.analyzer = nil
        handover?.cancel(); handover = nil
        let needsUpdate = !isEmpty || unavailable != nil
        settled = ""; volatile = ""; quick = nil; unavailable = nil
        if needsUpdate { changed?() }
        return released
    }

    // A stuck SDK drain must not retain the side array forever. Buffer owners
    // still hold their associated leases after the deadline clears the array.
    static func releaseLeases(_ held: HeldLeases?, deadline: Duration = .seconds(1),
                              finish: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let timeout = Task {
            do { try await Task.sleep(for: deadline) } catch { return }
            // SDK-retained buffers keep their leases charged until the PCM is actually released.
            held?.clear()
        }
        Task {
            await finish()
            held?.clear()
            timeout.cancel()
        }
        return timeout
    }

    private func run(_ stream: AsyncStream<AnalyzerInput>, id: Int) async {
        guard id == session, !Task.isCancelled else { return finish(id) }
        guard authorization() == .authorized else { return finish(id, unavailable: .permission) }
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechLanguageStore.locale(),
              id == session else { return await runLegacy(stream, id: id) }
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                       reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        guard await AssetInventory.status(forModules: [module]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              // The recording is 16 kHz mono Int16; anything else would need a converter.
              format.commonFormat == .pcmFormatInt16, format.sampleRate == 16_000, format.channelCount == 1,
              id == session else { return await runLegacy(stream, id: id) }
        localeIdentifier = locale.identifier
        let analyzer = SpeechAnalyzer(modules: [module])
        self.analyzer = analyzer
        tasks.append(Task { [weak self] in
            do {
                for try await result in module.results {
                    guard let self, id == session else { return }
                    report(String(result.text.characters), final: result.isFinal)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(id, unavailable: .recognition)
            }
        })
        do { try await analyzer.start(inputSequence: stream) }
        catch { if !Task.isCancelled { finish(id, unavailable: .recognition) } }
    }

    // An existing legacy on-device asset can provide partial words even when
    // the newer SpeechTranscriber asset is absent. Never fall back to a server.
    private func runLegacy(_ stream: AsyncStream<AnalyzerInput>, id: Int) async {
        guard id == session, !Task.isCancelled else { return }
        let recognizer = SpeechLanguageStore.recognitionOrder.compactMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }
            .first { $0.isAvailable && $0.supportsOnDeviceRecognition }
        guard let recognizer else {
            let language = SpeechLanguageStore.choice.active.map(SpeechLanguageStore.name) ?? "your language"
            return finish(id, unavailable: .localRecognizer(language: language))
        }
        localeIdentifier = recognizer.locale.identifier
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.contextualStrings = Array(keyterms().prefix(100))
        let recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor [weak self] in
                guard let self, self.session == id else { return }
                if let text {
                    if final { self.settled = String(text.suffix(Self.characterLimit)); self.volatile = "" }
                    else { self.volatile = String(text.suffix(Self.characterLimit)) }
                    self.changed?()
                }
                if failed { self.finish(id, unavailable: .recognition) }
            }
        }
        defer { request.endAudio(); recognition.cancel() }
        for await input in stream {
            guard id == session, !Task.isCancelled else { break }
            request.append(input.buffer)
        }
        withExtendedLifetime(recognizer) {}
    }

    // No preview this time: stop buffering audio for it.
    private func finish(_ id: Int, unavailable reason: Unavailable? = nil) {
        guard id == session else { return }
        input?.finish(); input = nil
        if let reason, unavailable != reason { unavailable = reason; changed?() }
    }
}

// A retained audio tap must not retain the finished stream's queued PCM.
private final class PreviewInput: @unchecked Sendable {
    let leases = HeldLeases()
    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    init(_ continuation: AsyncStream<AnalyzerInput>.Continuation) { self.continuation = continuation }
    func append(_ buffer: AVAudioPCMBuffer, lease: AudioLease) {
        lock.withLock {
            if let continuation, case .enqueued = continuation.yield(AnalyzerInput(buffer: buffer)) {
                leases.add(lease, buffer: buffer)
            }
        }
    }
    func finish() {
        lock.withLock {
            continuation?.finish()
            continuation = nil
        }
    }
}

// Hold every accepted lease through session teardown. Buffer ownership also keeps
// queued PCM charged if the framework retains it after teardown has returned.
final class HeldLeases: @unchecked Sendable {
    private nonisolated(unsafe) static var leaseKey: UInt8 = 0
    private let lock = NSLock()
    private var leases: [AudioLease] = []
    func add(_ lease: AudioLease, buffer: AVAudioPCMBuffer) {
        objc_setAssociatedObject(buffer, &Self.leaseKey, lease, .OBJC_ASSOCIATION_RETAIN)
        lock.withLock { leases.append(lease) }
    }
    func clear() { lock.withLock { leases.removeAll() } }
}

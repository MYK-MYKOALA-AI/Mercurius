import Foundation
import AVFoundation
import Speech
import CursusCore

enum SpeechBackend: String { case apple }

@MainActor protocol SpeechInput {
    var budget: AudioBudget { get }
    var level: Float { get }
    var durationLimitReached: Bool { get }
    var failure: AudioFailure? { get }
    func prepare() throws
    func start() throws
    func setPreviewTap(_ tap: (@Sendable (AVAudioPCMBuffer, AudioLease) -> Void)?)
    func finish(allowInterruptedInput: Bool) throws -> AudioBatch
    func close()
}

extension NativeAudio: SpeechInput {}

@MainActor final class LocalSpeech {
    private(set) var audioHighWater = 0
    // Which engine produced the latest transcript, for the recording pill.
    private(set) var lastEngine: SpeechBackend?
    // Per-recording facts for the delivery log: recognition time and, when the
    // selected engine failed over, why.
    private(set) var lastSpeechMillis: Int?
    private(set) var lastFallbackReason: String?
    var keyterms: () -> [String] = { Vocabulary.seed }
    var cleanup: ((String, _ budget: TimeInterval, CleanupContext) async -> CleanupOutcome)?
    var recordedFacts: ((Facts) -> Void)?
    private var activeRecoveryConfiguration: RecoveryConfiguration?
    private(set) var cleanupContext = CleanupContext()
    private var recognizing: UInt64?
    func isFinalizing(_ generation: UInt64) -> Bool { recognizing == generation }
    // A reference to the same bounded batch, released on close or timeout.
    private var pendingAudio: AudioBatch?
    private var savedRecording: AudioOutbox.Item?
    var savedRecordingID: UUID? { savedRecording?.id }
    var recordingSave: RecordingSave {
        guard let savedRecording, (recoveryOutbox ?? .shared).url(for: savedRecording) != nil else { return .notSaved }
        return .saved
    }

    func preserveForInterruption(policy: Policy, permitted: Bool) {
        guard permitted, let admitted, policy.interruptibleRecording == admitted, !permissionsRevoked else { return }
        saveBeforeQuit()
    }

    @discardableResult func saveBeforeQuit() -> RecordingSave {
        guard let admitted else { return recordingSave }
        if running {
            running = false
            liveInput?.finish()
            pendingAudio = try? audio.finish(allowInterruptedInput: true)
        }
        _ = saveTimedOutAudio(admitted)
        return recordingSave
    }
    private struct PreparationFailure: Error { let reason: String }
    private var preparationFailure: PreparationFailure?
    // Margin kept between cleanup and the policy's finalisation deadline.
    static let deliveryMargin: TimeInterval = 1
    // What happened to the latest recording, for History and the delivery log.
    // It holds transcript text, so it expires with the recovery window.
    struct Facts: Equatable {
        let generation: UInt64
        let raw: String
        let engine: SpeechBackend
        let speechMillis: Int
        let fallback: String?
        var cleanup: CleanupOutcome?
        let at: TimeInterval
        var dictionaryCorrections: [String] = []
        var language: String? = nil
        func expired(now: TimeInterval) -> Bool { now - at >= Policy.recoveryLifetime }
    }
    private(set) var lastFacts: Facts?
    func purgeExpiredFacts(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if lastFacts?.expired(now: now) == true { lastFacts = nil }
    }
    var level: Float { audio.level }
    // Rough on-device text shown while the user talks; never delivered.
    let preview: LivePreview
    private struct Draft: Sendable {
        let heard: String
        let vocabulary: Vocabulary
        let language: String?
        let spokenBreaks: Bool

        var result: LiveTranscript {
            TranscriptCleanup.live(heard, vocabulary: vocabulary, language: language, spokenBreaks: spokenBreaks)
        }

        @concurrent func corrected() async -> LiveTranscript { result }
    }

    private var draft: Draft {
        Draft(heard: preview.draftText,
              vocabulary: cleanupContext.vocabulary ?? Vocabulary(terms: []),
              language: analyzer?.language, spokenBreaks: cleanupContext.spokenBreaks)
    }
    var liveTranscript: LiveTranscript { draft.result }

    // The preview holds the latest hypothesis. Only one cleanup can run, and
    // an update during cleanup supersedes its result without queuing more work.
    private var previewRevision: UInt64 = 0
    private var previewDirty = false
    private var updatingPreview = false

    func observePreview(allowed: @escaping (UInt64) -> Bool = { _ in true },
                        _ show: @escaping (UInt64, LiveTranscript, Bool, LivePreview.Unavailable?) -> Void) {
        preview.changed = { [weak self] in
            guard let self else { return }
            previewRevision &+= 1
            previewDirty = running && previewEnabled && admitted.map(allowed) == true
            if running, !previewEnabled, let id = admitted, allowed(id) {
                show(id, LiveTranscript(text: ""), false, nil)
            }
            guard previewDirty, !updatingPreview else { return }
            updatingPreview = true
            Task { [weak self] in
                guard let self else { return }
                defer { self.updatingPreview = false }
                while previewDirty, running, previewEnabled, let id = admitted {
                    previewDirty = false
                    let revision = previewRevision
                    let live = await draft.corrected()
                    guard valid(id), running, previewEnabled, revision == previewRevision, allowed(id) else { continue }
                    show(id, live, preview.isPending, preview.unavailable)
                }
            }
        }
    }
    var quickPreview: QuickPreview? = QuickPreview()
    var previewEnabled = true {
        didSet {
            if oldValue && !previewEnabled {
                quickPreview?.stop()
                preview.end()
            }
        }
    }
    @MainActor struct DisplayActivity {
        let begin: (ProcessInfo.ActivityOptions, String) -> any NSObjectProtocol
        let end: (any NSObjectProtocol) -> Void

        static let system = DisplayActivity(
            begin: { ProcessInfo.processInfo.beginActivity(options: $0, reason: $1) },
            end: { ProcessInfo.processInfo.endActivity($0) }
        )
    }
    private let displayActivity: DisplayActivity?
    private var displayToken: (any NSObjectProtocol)?

    private func releaseDisplay() {
        guard let token = displayToken else { return }
        displayToken = nil
        displayActivity?.end(token)
    }

    isolated deinit { quickPreview?.stop(); releaseDisplay() }

    private let audio: any SpeechInput
    private let microphoneStatus: @MainActor () -> Authorization
    private let speechStatus: @MainActor () -> Authorization
    private let recoveryOutbox: AudioOutbox?
    private let prepareLocalSpeech: @MainActor (Bool) async throws -> (Availability, (any LocalRecognizer)?)
    private var startupTask: Task<Void, Never>?
    private var recognitionTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var cleanupSerial: UInt64 = 0
    private var analyzer: (any LocalRecognizer)?
    private var liveInput: DictationStream?
    private var liveStarted = false
    var liveFinishLimit: Duration = .seconds(3)
    private var stopped = false
    init(audio: (any SpeechInput)? = nil,
         displayActivity: DisplayActivity? = nil,
         microphoneStatus: @escaping @MainActor () -> Authorization = LocalSpeech.systemMicrophoneStatus,
         speechStatus: @escaping @MainActor () -> Authorization = LocalSpeech.systemSpeechStatus,
         recoveryOutbox: AudioOutbox? = nil,
         preview: LivePreview = LivePreview(),
         prepareLocalSpeech: @escaping @MainActor (Bool) async throws -> (Availability, (any LocalRecognizer)?) = LocalSpeech.systemRecognizer) {
        self.displayActivity = displayActivity
        self.preview = preview
        self.audio = audio ?? NativeAudio(outboxDirectory: recoveryOutbox?.directory ?? AudioOutbox.defaultDirectory)
        self.microphoneStatus = microphoneStatus
        self.speechStatus = speechStatus
        self.recoveryOutbox = recoveryOutbox
        self.prepareLocalSpeech = prepareLocalSpeech
    }
    private var admitted: UInt64?
    // Only dictation uses this lifecycle. Meter tests use NativeAudio directly.
    // Hold off idle display sleep only, never an explicit sleep or lock.
    private var running = false {
        didSet {
            guard oldValue != running else { return }
            if running {
                displayToken = displayActivity?.begin(.idleDisplaySleepDisabled, "Active voice dictation")
            } else {
                quickPreview?.stop()
                releaseDisplay()
            }
        }
    }
    var updated: (() -> Void)?
    var event: ((Event) -> Void)?

    var retryLocal: @MainActor (Data) async -> (text: String, language: String)? = LocalFileRetry.transcribe

    struct RetriedTranscript {
        let text: String
        let language: String?
        let admission: AudioOutbox.RetryAdmission
    }

    func retry(_ item: AudioOutbox.Item, outbox: AudioOutbox = .shared) async -> RetriedTranscript? {
        guard !stopped, !Task.isCancelled, let (admission, wav) = outbox.admitRetry(item) else { return nil }
        let result = await retryLocal(wav)
        guard !stopped, !Task.isCancelled, outbox.authorizes(admission), let result else { return nil }
        return RetriedTranscript(text: result.text, language: result.language, admission: admission)
    }

    enum RetryOutcome: Equatable {
        case saved, cancelled, failed(String)
    }

    // The recording's deadline controls admission only. Its token remains
    // revocable through cleanup, until history has accepted the result.
    func recover(_ item: AudioOutbox.Item, outbox: AudioOutbox, history: DictationHistory,
                 words: SpokenTotals, context: CleanupContext,
                 permitted: () -> Bool) async -> RetryOutcome {
        func allowed() -> Bool { !stopped && !Task.isCancelled && permitted() && !permissionsRevoked }
        func failure(_ reason: String) -> RetryOutcome {
            let status = outbox.url(for: item) == nil ? "The recording is no longer available."
                : "You can retry while the recording is available."
            return .failed(reason + " " + status)
        }
        guard allowed() else { return .cancelled }
        guard let result = await retry(item, outbox: outbox) else {
            return allowed() ? failure("Couldn’t transcribe the recording.") : .cancelled
        }
        guard allowed(), outbox.authorizes(result.admission) else { return .cancelled }
        let heard = result.text
        guard heard.utf8.count <= Policy.textLimit else { return failure("The transcript was too long.") }
        guard !heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return failure("Couldn’t hear any words.")
        }
        var options = context
        options.savedConfiguration = .recovered
        options.language = result.language
        let cleaned = await cleanup?(heard, 4, options)
        guard allowed(), outbox.authorizes(result.admission) else { return .cancelled }
        let text = cleaned?.text ?? options.rules(heard, vocabulary: options.vocabulary ?? Vocabulary(terms: []))
        guard text.utf8.count <= Policy.textLimit else { return failure("The transcript was too long.") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return failure("There were no words to save.")
        }
        let row = DictationItem(text: text, at: Date())
        guard allowed(), let saved = outbox.finishRetry(result.admission, save: {
            history.saveRecovery(row, permitted: true)
        }) else { return .cancelled }
        guard saved else { return failure("Couldn’t save the transcript to history.") }
        words.awaitCopy(row.id, count: SpokenTotals.wordCount(heard))
        return .saved
    }

    private static func systemMicrophoneStatus() -> Authorization {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .notDetermined: return .unknown
        default: return .denied
        }
    }
    private static func systemSpeechStatus() -> Authorization {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .authorized
        case .notDetermined: return .unknown
        default: return .denied
        }
    }
    private static func systemRecognizer(showPreview: Bool) async -> (Availability, (any LocalRecognizer)?) {
        let (availability, module) = await systemInspection(live: showPreview)
        return (availability, module.map { AppleRecognizer($0, volatileResults: showPreview) })
    }
    private static func systemInspection(live: Bool = false) async -> (Availability, SpeechTranscriber?) {
        guard SpeechTranscriber.isAvailable else {
            return (Availability(frameworkAvailable: false, localeSupported: false,
                assetsInstalled: false, microphone: systemMicrophoneStatus(), speech: systemSpeechStatus()), nil)
        }
        guard let locale = await SpeechLanguageStore.locale() else {
            return (Availability(frameworkAvailable: true, localeSupported: false,
                assetsInstalled: false, microphone: systemMicrophoneStatus(), speech: systemSpeechStatus()), nil)
        }
        // The progressive preset trades accuracy for latency. Ask only for
        // tentative updates, preserving the full transcription context.
        var preset = SpeechTranscriber.Preset.transcription
        if live { preset.reportingOptions.insert(.volatileResults) }
        let module = SpeechTranscriber(locale: locale, preset: preset)
        let installed = await AssetInventory.status(forModules: [module]) == .installed
        return (Availability(frameworkAvailable: true, localeSupported: true,
            assetsInstalled: installed, microphone: systemMicrophoneStatus(), speech: systemSpeechStatus()), module)
    }
    private func valid(_ id: UInt64) -> Bool { admitted == id && !Task.isCancelled }
    func startup(_ generation: UInt64, context: CleanupContext = CleanupContext()) {
        if let admitted { close(admitted) }
        guard !stopped else { return }
        let previousStartup = startupTask
        let previousRecognition = recognitionTask
        admitted = generation
        savedRecording = nil
        activeRecoveryConfiguration = .recovered
        cleanupContext = context
        let frozenTerms = context.vocabulary?.terms ?? keyterms()
        preview.keyterms = { frozenTerms }
        startupTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard valid(generation) else { return }
                // Only setup may request access. Never trigger a prompt from the tap.
                guard microphoneStatus() == .authorized, speechStatus() == .authorized else {
                    fail(generation, "Check Microphone and Speech Recognition in System Settings.")
                    return
                }
                try audio.prepare()
                event?(.inputReady(generation))
                guard valid(generation) else { return }
                // Drain the previous SDK work while the new recording accumulates.
                await previousStartup?.value
                await previousRecognition?.value
                await cleanupTask?.value
                guard valid(generation) else { return }
                do {
                    let wantsPreview = previewEnabled && running
                    do {
                        try await prepareRecording(generation, preview: wantsPreview)
                    } catch {
                        // An optional reporting mode must not make an otherwise
                        // usable final-only recognizer unavailable.
                        guard wantsPreview, valid(generation), !permissionsRevoked else { throw error }
                        liveInput?.finish()
                        liveInput = nil
                        audio.setPreviewTap(nil)
                        await cleanupTask?.value
                        guard valid(generation) else { return }
                        try await prepareRecording(generation, preview: false)
                    }
                    guard valid(generation), let module = analyzer else { return }
                    if running, let input = liveInput {
                        do {
                            if previewEnabled, let locale = module.previewLocale {
                                quickPreview?.start(input, locale: locale, accurateAhead: { [weak self] in
                                    self?.preview.accurateAhead == true
                                }) { [weak self] words in
                                    guard let self, self.admitted == generation, self.running, self.previewEnabled else { return }
                                    self.preview.showQuick(words)
                                }
                            }
                            try await module.start(input) { [weak self] text, final in
                                guard let self, self.valid(generation), self.running, self.previewEnabled else { return }
                                self.preview.report(text, final: final)
                                self.quickPreview?.checkForStall()
                            }
                            guard valid(generation) else { return }
                            liveStarted = running
                        } catch {
                            input.finish()
                            if valid(generation) {
                                quickPreview?.stop()
                                audio.setPreviewTap(nil)
                            }
                        }
                    }
                }
            } catch {
                guard valid(generation) else { return }
                let failure = error as? PreparationFailure ?? PreparationFailure(reason: "Recording setup failed")
                // Only a normal stop may preserve the batch. Cancel and short
                // holds close the session without ever running recognition.
                if running || pendingAudio != nil {
                    preparationFailure = failure
                } else {
                    fail(generation, failure.reason)
                }
            }
        }
    }
    private func prepareRecording(_ id: UInt64, preview: Bool) async throws {
        let (availability, inspected) = try await prepareLocalSpeech(preview)
        guard valid(id) else { throw CancellationError() }
        guard availability.microphone == .authorized, availability.speech == .authorized else {
            fail(id, "Permission revoked")
            return
        }
        guard availability.ready, let instance = inspected else {
            throw PreparationFailure(reason: availability.explanation)
        }
        try await prepare(instance, id: id)
    }
    private func prepare(_ instance: any LocalRecognizer, id: UInt64) async throws {
        analyzer = instance
        do { try await instance.prepare() }
        catch {
            retireAnalyzer(instance)
            if error as? AudioFailure == .format {
                throw PreparationFailure(reason: "Local speech has no compatible audio format")
            }
            throw error
        }
        if !valid(id) { retireAnalyzer(instance) }
    }
    private func retireAnalyzer(_ instance: any LocalRecognizer) {
        // close() may already have retired it during prepareToAnalyze.
        guard analyzer === instance else { return }
        analyzer = nil
        let previous = cleanupTask
        cleanupSerial &+= 1
        let serial = cleanupSerial
        cleanupTask = Task { [weak self] in
            await previous?.value
            await instance.cancel()
            guard self?.cleanupSerial == serial else { return }
            self?.cleanupTask = nil
            self?.updated?()
        }
    }
    func capture(_ generation: UInt64) {
        guard admitted == generation, !running, pendingAudio == nil else { return }
        do {
            let input = DictationStream()
            liveInput = input
            audio.setPreviewTap { input.append($0, $1) }
            try audio.start(); running = true
        }
        catch { fail(generation, "Microphone capture could not start") }
    }
    func poll() {
        guard let admitted, running else { return }
        if audio.durationLimitReached {
            event?(.captureLimitReached(admitted))
            return
        }
        if audio.failure != nil {
            // The policy applies the held-tap threshold. Device changes can
            // still seal, and a converter failure leaves its completed prefix.
            event?(.inputChanged(admitted))
        }
    }
    func finalize(_ generation: UInt64) {
        guard admitted == generation, running else { return }
        running = false
        preview.end()
        if liveInput == nil { audio.setPreviewTap(nil) }
        let stoppedAt = ProcessInfo.processInfo.systemUptime
        let batch: AudioBatch
        do { batch = try audio.finish(allowInterruptedInput: true) }
        catch {
            fail(generation, "Audio capture could not be finalized; no transcript was produced")
            return
        }
        // Event handlers can synchronously invalidate and close this recording.
        pendingAudio = batch
        liveInput?.finish()
        if batch.durationLimitReached { event?(.captureLimitReached(generation)) }
        let duration = Double(batch.frames) / 16_000
        let budget = Policy.finalizationBudget(captured: duration)
        event?(.audioSealed(generation, seconds: duration))
        guard admitted == generation else { return }
        let context = cleanupContext
        recognizing = generation
        let preparation = startupTask
        recognitionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if recognizing == generation { recognitionTask = nil; recognizing = nil }
                updated?()
            }
            await preparation?.value
            guard valid(generation) else { return }
            do {
                if let preparationFailure { throw preparationFailure }
                let raw = try await recognize(batch, id: generation)
                audioHighWater = batch.budget.highWater
                guard let engine = lastEngine else { return }
                let facts = Facts(generation: generation, raw: raw, engine: engine,
                    speechMillis: lastSpeechMillis ?? 0, fallback: lastFallbackReason, cleanup: nil,
                    at: ProcessInfo.processInfo.systemUptime, language: analyzer?.language)
                let left = budget - Self.deliveryMargin - (ProcessInfo.processInfo.systemUptime - stoppedAt)
                guard let text = await finishRecognized(facts, context: context, budget: left,
                    isCurrent: { self.valid(generation) }) else { return }
                guard text.utf8.count <= Policy.textLimit else {
                    let kept = saveTimedOutAudio(generation)
                    fail(generation, kept ? "Result exceeds 256 KiB. Recording saved for retry." : "Result exceeds 256 KiB. Recording was not saved.")
                    return
                }
                event?(.final(generation, text))
            } catch {
                audioHighWater = batch.budget.highWater
                if valid(generation) {
                    // Keep the audio so it can be retried instead of spoken again.
                    let kept = saveTimedOutAudio(generation)
                    let reason = ((error as? PreparationFailure)?.reason).map { " (\($0))" } ?? ""
                    let failure = (recoveryOutbox ?? .shared).problem ?? "Transcription failed\(reason). Recording was not saved."
                    fail(generation, kept ? "Transcription failed\(reason); the recording is kept for 10 minutes. Retry it from the panel." : failure)
                }
            }
        }
    }
    func saveTimedOutAudio(_ generation: UInt64) -> Bool {
        guard admitted == generation, let batch = pendingAudio else { return false }
        pendingAudio = nil
        return retainFailedAudio(batch)
    }
    func retainFailedAudio(_ batch: AudioBatch, outbox: AudioOutbox? = nil) -> Bool {
        guard let (wav, lease) = try? NativeAudio.wav(batch) else {
            batch.checkpoint?.releaseForRecovery()
            return false
        }
        defer { withExtendedLifetime(lease) {} }
        // One identity survives a crash between index commit and PCM removal.
        savedRecording = (outbox ?? recoveryOutbox ?? .shared).save(wav, configuration: activeRecoveryConfiguration,
                                                                    checkpointID: batch.checkpoint?.id)
        guard savedRecording != nil else {
            batch.checkpoint?.releaseForRecovery()
            return false
        }
        batch.checkpoint?.discard()
        return true
    }
    private func recognize(_ batch: AudioBatch, id: UInt64) async throws -> String {
        guard valid(id), speechStatus() == .authorized else { throw AudioFailure.device }
        let began = ProcessInfo.processInfo.systemUptime
        let text = try await recognizeApple(batch, id: id)
        lastEngine = .apple
        lastSpeechMillis = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
        return text
    }
    private func recognizeApple(_ source: AudioBatch, id: UInt64) async throws -> String {
        guard valid(id), let analyzer else { throw CancellationError() }
        if let input = liveInput, liveStarted, input.covers(source.frames),
           let text = await analyzer.liveResult(within: liveFinishLimit), valid(id), input.drained(source.frames),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        guard valid(id) else { throw CancellationError() }
        liveInput = nil
        let text = try await analyzer.transcribe(source)
        guard valid(id) else { throw CancellationError() }
        return text
    }

    // Delivery still requires the current generation after an asynchronous polish pass.
    func finishRecognized(_ recognized: Facts, context: CleanupContext, budget: TimeInterval,
                          isCurrent: () -> Bool) async -> String? {
        var facts = recognized
        facts.dictionaryCorrections = context.vocabulary?.appliedCorrections(in: facts.raw) ?? []
        if isCurrent() {
            event?(.recognizedSpeech(facts.generation, facts.raw, context.vocabulary ?? Vocabulary(terms: []),
                                     language: facts.language, spokenBreaks: context.spokenBreaks))
        }
        if isCurrent(), !facts.raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let cleanup {
            var context = context
            context.language = facts.language
            facts.cleanup = await cleanup(facts.raw, budget, context)
        }
        lastFacts = facts
        recordedFacts?(facts)
        guard isCurrent() else { return nil }
        return facts.cleanup?.text ?? facts.raw
    }
    private func fail(_ id: UInt64, _ message: String) {
        guard admitted == id else { return }
        running = false
        audioHighWater = audio.budget.highWater
        event?(.recognitionFailed(id, message))
    }
    // Policy closes the adapter before the same pump submits history.
    private var handoff: (generation: UInt64, spool: RecordingSpool)?
    func takeCheckpoint(for generation: UInt64) -> RecordingSpool? {
        guard handoff?.generation == generation else { return nil }
        defer { handoff = nil }
        return handoff?.spool
    }
    // Otherwise the next purge would bring the recording back as one that failed.
    func dropCheckpoint() {
        handoff?.spool.discard()
        handoff = nil
    }

    func close(_ generation: UInt64, keepingForHistory: Bool = false) {
        guard admitted == generation else { return }
        running = false
        if let checkpoint = pendingAudio?.checkpoint {
            if keepingForHistory { dropCheckpoint(); handoff = (generation, checkpoint) }
            else { checkpoint.discard() }
        }
        admitted = nil
        activeRecoveryConfiguration = nil
        preparationFailure = nil
        liveInput?.finish()
        liveInput = nil
        liveStarted = false
        pendingAudio = nil
        preview.end()
        // Retain owners until their SDK operation actually returns. A canceled
        // Task is not proof that Apple's non-cancellable work has finished.
        startupTask?.cancel()
        recognitionTask?.cancel()
        audioHighWater = max(audioHighWater, audio.budget.highWater)
        audio.close()
        if let analyzer {
            retireAnalyzer(analyzer)
        }
        analyzer = nil
    }
    func shutdown() {
        stopped = true
        if let admitted { close(admitted) }
        event = nil; updated = nil
    }
    var permissionsRevoked: Bool {
        microphoneStatus() == .denied || speechStatus() == .denied
    }
}

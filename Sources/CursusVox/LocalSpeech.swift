import Foundation
import AVFoundation
import Speech
import CursusCore

enum SpeechBackend: String { case apple, cloud }

// Engines to try, in order, for one recording. Choosing Apple never uploads.
enum RecognitionPlan {
    @MainActor static func run(selected: SpeechBackend, cloudKey: Bool,
        appleReady: () async -> Bool, attempt: (SpeechBackend) async throws -> String) async throws -> String {
        var lastError: Error = AudioFailure.device
        for engine in engines(selected: selected, cloudKey: cloudKey, appleReady: true) {
            try Task.checkCancellation()
            if engine == .apple {
                guard await appleReady() else { break }
                try Task.checkCancellation()
            }
            do { return try await attempt(engine) }
            catch { lastError = error }
        }
        throw lastError
    }
    static func engines(selected: SpeechBackend, cloudKey: Bool, appleReady: Bool) -> [SpeechBackend] {
        switch selected {
        case .apple: return appleReady ? [.apple] : []
        case .cloud: return (cloudKey ? [.cloud] : []) + (appleReady ? [.apple] : [])
        }
    }
}

struct LocalSpeechReadiness {
    let availability: Availability
    var status: HealthStatus { availability.ready ? .ready : .needsAttention }
    var message: String { availability.ready ? "On-device speech ready" : availability.explanation }
    // nil means the asynchronous discovery has not finished, not that setup failed.
    static func homeStatus(_ readiness: Self?) -> String? {
        guard let readiness else { return "Checking speech…" }
        return readiness.availability.ready ? nil : "Needs setup"
    }
}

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
    private(set) var localReadiness: LocalSpeechReadiness?
    private(set) var discovery = "Checking installed local speech"
    private(set) var backend: SpeechBackend = .apple
    private(set) var audioHighWater = 0
    // Which engine produced the latest transcript, for the recording pill.
    private(set) var lastEngine: SpeechBackend?
    // Per-recording facts for the delivery log: recognition time and, when the
    // selected engine failed over, why.
    private(set) var lastSpeechMillis: Int?
    private(set) var lastFallbackReason: String?
    // Why the cloud engine failed last, shown with a failed dictation; never response text.
    private var lastCloudFailure: String?
    private(set) var lastSpeechCost: Double?
    private(set) var lastSpeechModel: String?   // the OpenRouter model that transcribed it
    // The user's dictionary terms, read per recording and sent to Grok as key terms.
    var keyterms: () -> [String] = { Vocabulary.seed }
    var replacements: () -> [String: String] = { [:] }
    // Runs between recognition and delivery (rule pass, then optional AI pass).
    // Gets the time left before the policy's finalisation deadline and whether
    // the selected engine already failed over (then the AI pass is skipped).
    var cleanup: ((String, _ budget: TimeInterval, _ fellBack: Bool, CleanupContext) async -> CleanupOutcome)?
    // Completed provider work is billed even when cancellation prevents delivery.
    var usage: ((UsageEvent) -> Void)? {
        didSet { cloud.usage = usage; scribe.usage = usage }
    }
    var usageAdmission: ((UsageEvent) -> Bool)? {
        didSet { cloud.usageAdmission = usageAdmission; scribe.usageAdmission = usageAdmission }
    }
    var recordedFacts: ((Facts) -> Void)?
    var recoveryConfiguration: RecoveryConfiguration?
    private var activeRecoveryConfiguration: RecoveryConfiguration?
    private var activeKeyterms: [String] = []
    private(set) var effectiveSpeechModel = CloudSpeech.model
    private(set) var cleanupContext = CleanupContext()
    private var recognizing: UInt64?
    func isFinalizing(_ generation: UInt64) -> Bool { recognizing == generation }
    // A reference to the same bounded batch, released on close or timeout.
    private var pendingAudio: AudioBatch?
    private struct PreparationFailure: Error { let reason: String }
    private var preparationFailure: PreparationFailure?
    // Margin kept between cleanup and the policy's 15-second finalisation deadline.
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
        var speechCost: Double? = nil   // US$ OpenRouter charged for the transcription
        var speechModel: String? = nil  // which OpenRouter model transcribed it
        var usageRecordingID: UUID? = nil
        var dictionaryCorrections: [String] = []
        var speechCredits = false       // billed to ElevenLabs credits, not dollars
        func expired(now: TimeInterval) -> Bool { now - at >= Policy.recoveryLifetime }
    }
    enum Retention { case recoverable, transient }
    private let retention: Retention
    private(set) var lastFacts: Facts?
    func purgeExpiredFacts(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if lastFacts?.expired(now: now) == true { lastFacts = nil }
    }
    var level: Float { audio.level }
    // Rough on-device text shown while the user talks; never delivered.
    let preview: LivePreview
    var previewEnabled = true
    private let audio: any SpeechInput
    private let microphoneStatus: @MainActor () -> Authorization
    private let speechStatus: @MainActor () -> Authorization
    private let recoveryOutbox: AudioOutbox?
    private let prepareLocalSpeech: @MainActor (Bool) async throws -> (Availability, (any LocalRecognizer)?)
    private var discoveryTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var recognitionTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var cleanupSerial: UInt64 = 0
    private var analyzer: (any LocalRecognizer)?
    private var liveInput: DictationStream?
    private var liveStarted = false
    var liveFinishLimit: Duration = .seconds(3)
    private let cloud = CloudSpeech()
    private var selectedCloudKey: String?
    private var credentialTask: Task<Void, Never>?
    private var credentialWatchdog: Task<Void, Never>?
    private var credentialUnresponsive = false
    private let passiveCredentialDeadline: Duration
    private let interactiveCredentialDeadline: Duration
    private var stopped = false
    private let credentialRead: @Sendable () -> String?
    private let credentialAuthorize: @Sendable () -> String?
    private let scribeCredentialRead: @Sendable () -> String?
    private var credentialInteractive = false
    private var authorizationPending = false
    init(credentialRead: @escaping @Sendable () -> String? = { CloudCredentials.load() },
         credentialAuthorize: @escaping @Sendable () -> String? = { CloudCredentials.authorize() },
         scribeCredentialRead: @escaping @Sendable () -> String? = { CloudCredentials.loadElevenLabs() },
         passiveCredentialDeadline: Duration = .seconds(5),
         interactiveCredentialDeadline: Duration = .seconds(30),
         retention: Retention = .recoverable,
         audio: any SpeechInput = NativeAudio(),
         microphoneStatus: @escaping @MainActor () -> Authorization = LocalSpeech.systemMicrophoneStatus,
         speechStatus: @escaping @MainActor () -> Authorization = LocalSpeech.systemSpeechStatus,
         recoveryOutbox: AudioOutbox? = nil,
         preview: LivePreview = LivePreview(),
         prepareLocalSpeech: @escaping @MainActor (Bool) async throws -> (Availability, (any LocalRecognizer)?) = LocalSpeech.systemRecognizer) {
        self.preview = preview
        self.audio = audio
        self.microphoneStatus = microphoneStatus
        self.speechStatus = speechStatus
        self.recoveryOutbox = recoveryOutbox
        self.prepareLocalSpeech = prepareLocalSpeech
        self.retention = retention
        self.scribeCredentialRead = scribeCredentialRead
        self.credentialRead = credentialRead
        self.credentialAuthorize = credentialAuthorize
        self.passiveCredentialDeadline = passiveCredentialDeadline
        self.interactiveCredentialDeadline = interactiveCredentialDeadline
    }
    var cloudCredentialReady: Bool { elevenLabsDirect ? elevenLabsKey != nil : selectedCloudKey != nil }
    var credentialReadPending: Bool { elevenLabsDirect ? scribeCredentialTask != nil : credentialTask != nil }
    var credentialUnresponsiveNow: Bool { elevenLabsDirect ? scribeCredentialUnresponsive : credentialUnresponsive }
    private var admitted: UInt64?
    private var running = false
    var updated: (() -> Void)?
    var event: ((Event) -> Void)?

    // Transcribes a saved recording again with the cloud engine (Grok or one-step).
    func retry(_ item: AudioOutbox.Item, oneStep: Bool, clean: Bool? = nil,
               outbox: AudioOutbox = .shared, protocolClasses: [AnyClass]? = nil, recordingID: UUID = UUID(), vocabulary: Vocabulary? = nil) async -> (text: String, costUSD: Double?)? {
        retryUsedScribeBackup = false
        let config = item.configuration ?? RecoveryConfiguration(engine: elevenLabsDirect ? .elevenLabs : backend == .apple ? .local : oneStep ? .oneStep : .cloud,
            speechModel: elevenLabsDirect ? ScribeSpeech.id(scribeModel) : transcriptionModel)
        guard let wav = outbox.data(item) else { return nil }
        let group = recordingID
        if config.engine == .local {
            guard let url = outbox.url(for: item) else { return nil }
            var attempt = UsageEvent(recordingID: group, provider: "apple-local", model: "apple-speech", operation: .retry, charge: 0)
            usage?(attempt)
            let text = await LocalFileRetry.transcribe(url)
            attempt.outcome = text == nil ? .failed : .succeeded; usage?(attempt)
            return text.map { ($0, nil) }
        }
        if config.engine == .elevenLabs {
            guard let key = elevenLabsKey ?? CloudCredentials.loadElevenLabs() else { return nil }
            let direct = ScribeSpeech(protocolClasses: protocolClasses); direct.usage = usage; direct.usageAdmission = usageAdmission
            direct.usageOperation = .retry; direct.usageRecordingID = group
            direct.model = ScribeSpeech.model(config.speechModel)
            guard let text = try? await direct.transcribe(wav: wav, key: key, keyterms: vocabulary?.terms ?? []), !text.isEmpty else { return nil }
            return (text, nil)
        }
        guard let key = cloudKey ?? CloudCredentials.load() else { return nil }
        let engine = CloudSpeech(protocolClasses: protocolClasses); engine.oneStep = config.engine == .oneStep
        engine.usage = usage; engine.usageAdmission = usageAdmission; engine.usageOperation = .retry; engine.usageRecordingID = group
        engine.transcriptionModel = config.speechModel; engine.liveModels = cloud.liveModels
        engine.cleans = { config.cleanupEnabled && config.smart }
        let rules = vocabulary.map { Dictionary($0.replacements.map { ($0.from, $0.to) }, uniquingKeysWith: { a,_ in a }) }
        engine.replacements = rules.map { value in { value } } ?? replacements
        do {
            let result = try await engine.transcribe(wav: wav, key: key, keyterms: vocabulary?.terms ?? keyterms())
            return (result.text, result.costUSD)
        } catch {
            // Same backup as live dictation: Scribe, when its key is saved, after a 404 or 5xx.
            guard config.engine == .cloud, CloudSpeech.tryNextModel(after: error),
                  let scribeKey = backupScribeKey ?? CloudCredentials.loadElevenLabs() else { return nil }
            let direct = ScribeSpeech(protocolClasses: protocolClasses); direct.usage = usage; direct.usageAdmission = usageAdmission
            direct.usageOperation = .retry; direct.usageRecordingID = group; direct.model = scribeModel
            guard let text = try? await direct.transcribe(wav: wav, key: scribeKey, keyterms: vocabulary?.terms ?? []), !text.isEmpty else { return nil }
            retryUsedScribeBackup = true
            return (text, nil)
        }
    }

    // Direct ElevenLabs Scribe on the user's credits instead of OpenRouter cloud.
    var elevenLabsDirect = false
    // The Scribe model picked in Settings, persisted by App. A direct recording freezes it
    // in its recovery configuration; the OpenRouter backup uses the current choice.
    var scribeModel = ScribeSpeech.defaultModel
    private(set) var elevenLabsKey: String?
    private var scribeCredentialTask: Task<Void, Never>?
    private var scribeCredentialWatchdog: Task<Void, Never>?
    private var scribeCredentialUnresponsive = false
    private func readScribeCredential(interactive: Bool = false) {
        guard !stopped, recordingDirect, elevenLabsKey == nil, scribeCredentialTask == nil else { return }
        scribeCredentialUnresponsive = false
        scribeCredentialWatchdog = Task { [weak self] in
            do { try await Task.sleep(for: interactive ? .seconds(30) : .seconds(5)) } catch { return }
            guard let self, !stopped, scribeCredentialTask != nil else { return }
            scribeCredentialUnresponsive = true
            discover()
        }
        let read = scribeCredentialRead
        scribeCredentialTask = Task { [weak self] in
            let key = await Task.detached {
                interactive ? CloudCredentials.authorizeElevenLabs() : read()
            }.value
            guard let self else { return }
            scribeCredentialWatchdog?.cancel(); scribeCredentialWatchdog = nil
            scribeCredentialTask = nil
            guard !Task.isCancelled, !stopped, (backend == .cloud && elevenLabsDirect) || (recordingBackend == .cloud && recordingDirect), !scribeCredentialUnresponsive else { return }
            elevenLabsKey = CloudCredentials.validated(key)
            discover()
        }
    }
    // An ElevenLabs key saved for direct Scribe also backs up OpenRouter speech. Read once,
    // off the main actor and without a prompt; nil when none is saved.
    private var backupScribeKey: String?
    private var backupScribeRead: Task<Void, Never>?
    // Re-read on every cloud selection, so a key saved or replaced later is picked up.
    private func readBackupScribeKey() {
        backupScribeRead?.cancel(); backupScribeRead = nil
        guard !stopped, !recordingDirect else { backupScribeKey = nil; return }
        let read = scribeCredentialRead
        backupScribeRead = Task { [weak self] in
            let key = await Task.detached { CloudCredentials.validated(read()) }.value
            guard let self, !Task.isCancelled, !stopped else { return }
            backupScribeKey = key; backupScribeRead = nil
        }
    }
    // Set when Scribe backed up OpenRouter: shown in History and the badge like any fallback,
    // because the audio went to a provider with standard retention. (A switch between
    // OpenRouter models is recorded as the delivery's speechModel instead.)
    private var cloudBackupNote: String?
    private var scribeBackupFailure: String?
    // The last panel retry went to ElevenLabs Scribe as a backup; App says so in History.
    private(set) var retryUsedScribeBackup = false
    // Scribe takes over only after a quick refusal (gone or provider down) and never for one-step,
    // whose single call already cleans; a key, credit or rate refusal is not a model problem.
    nonisolated static func scribeBacksUp(_ error: Error, oneStep: Bool, elapsed: TimeInterval) -> Bool {
        !oneStep && elapsed < 3 && CloudSpeech.tryNextModel(after: error)
    }
    // A preset belongs to this recording. Only Settings changes the global
    // selection and the lifetime of credentials loaded for that selection.
    var recordingBackend: SpeechBackend {
        activeRecoveryConfiguration.map { $0.engine == .local ? .apple : .cloud } ?? backend
    }
    private var recordingDirect: Bool {
        activeRecoveryConfiguration.map { $0.engine == .elevenLabs } ?? elevenLabsDirect
    }
    private var speechCredentialReady: Bool { recordingDirect ? elevenLabsKey != nil : cloudKey != nil }
    private var awaitingSpeechCredential: Bool {
        recordingDirect ? scribeCredentialTask != nil && !scribeCredentialUnresponsive
                        : credentialTask != nil && !credentialUnresponsive
    }
    private let scribe = ScribeSpeech()
    // Cloud speech as one step (hear and clean in one call) instead of Grok then cleanup.
    var liveSpeechModels: Set<String>? {
        get { cloud.liveModels }
        set { cloud.liveModels = newValue }
    }
    var oneStep: Bool {
        get { cloud.oneStep }
        set { cloud.oneStep = newValue }
    }
    var cloudModel: String { elevenLabsDirect ? ScribeSpeech.id(scribeModel) : cloud.model }
    // The picked transcription model, persisted by App; Grok until changed.
    var transcriptionModel: String {
        get { cloud.transcriptionModel }
        set { cloud.transcriptionModel = newValue }
    }
    // On-device speech with AI cleanup: the audio stays on this Mac, only the text is cleaned
    // in the cloud (measured 2026-10-13: 5.5% WER, cheapest of every engine tested).
    var cloudCleanupOnDevice = false
    func select(_ value: SpeechBackend) {
        guard !stopped else { return }
        if let admitted { close(admitted) }
        backend = value
        if value == .cloud && elevenLabsDirect { readScribeCredential() }
        else { elevenLabsKey = nil }
        if value == .cloud { readBackupScribeKey() }
        else { backupScribeRead?.cancel(); backupScribeRead = nil; backupScribeKey = nil }
        if value == .apple && !cloudCleanupOnDevice { selectedCloudKey = nil; authorizationPending = false }
        else if value == .apple, selectedCloudKey == nil, credentialTask == nil {
            startCredentialRead(credentialRead, interactive: false)
        }
        else if selectedCloudKey == nil && credentialTask == nil {
            startCredentialRead(credentialRead, interactive: false)
        }
        discover()
    }
    func authorizeCloudCredential() {
        if elevenLabsDirect {
            guard backend == .cloud, elevenLabsKey == nil else { return }
            readScribeCredential(interactive: true)
            discover(); return
        }
        guard !stopped, needsCloudKey, selectedCloudKey == nil else { return }
        if credentialTask != nil {
            guard !credentialUnresponsive else { return }
            // An explicit request survives one pending passive read, but repeated
            // clicks never queue another OS dialogue behind an active one.
            if !credentialInteractive { authorizationPending = true }
            return
        }
        startCredentialRead(credentialAuthorize, interactive: true)
        discover()
    }
    private func startCredentialRead(_ read: @escaping @Sendable () -> String?, interactive: Bool) {
        guard !stopped, credentialTask == nil else { return }
        credentialInteractive = interactive
        credentialUnresponsive = false
        let deadline = interactive ? interactiveCredentialDeadline : passiveCredentialDeadline
        credentialWatchdog = Task { [weak self] in
            do { try await Task.sleep(for: deadline) } catch { return }
            guard let self, !stopped, credentialTask != nil else { return }
            credentialUnresponsive = true
            authorizationPending = false
            if needsCloudKey { discover() }
        }
        // Native Security calls cannot be canceled. Retain one owner until the
        // call returns, then discard a result for a changed backend or shutdown.
        credentialTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { read() }.value
            guard let self else { return }
            credentialWatchdog?.cancel(); credentialWatchdog = nil
            credentialTask = nil; credentialInteractive = false
            let requested = authorizationPending
            authorizationPending = false
            guard !Task.isCancelled, !stopped, needsCloudKey || recordingBackend == .cloud else { return }
            guard !credentialUnresponsive else { discover(); return }
            selectedCloudKey = CloudCredentials.validated(result)
            if selectedCloudKey == nil && requested && needsCloudKey {
                startCredentialRead(credentialAuthorize, interactive: true)
            }
            discover()
        }
    }
    private var cloudKey: String? {
        selectedCloudKey
    }
    // The OpenRouter key, loaded only while Grok is selected. On-device mode keeps
    // text on the Mac too, so it gets the rule pass and no AI cleanup.
    // Grok, or on-device speech whose text is cleaned in the cloud.
    private var needsCloudKey: Bool { backend == .cloud || cloudCleanupOnDevice }
    func cleanupKey(saved: RecoveryConfiguration?) async -> String? {
        guard let saved else {
            if let activeRecoveryConfiguration {
                return activeRecoveryConfiguration.cleanupEnabled ? selectedCloudKey : nil
            }
            return openRouterKey
        }
        guard saved.cleanupEnabled, !stopped else { return nil }
        if let selectedCloudKey { return selectedCloudKey }
        let read = credentialRead
        let key = await Task.detached { CloudCredentials.validated(read()) }.value
        guard !stopped, !Task.isCancelled else { return nil }
        return key
    }
    var openRouterKey: String? { backend == .cloud || cloudCleanupOnDevice ? selectedCloudKey : nil }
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
    func discover() {
        discoveryTask?.cancel()
        let selected = backend
        localReadiness = nil
        if selected == .apple { discovery = "Checking installed local speech" }
        discoveryTask = Task { [weak self] in
            guard let self else { return }
            if selected == .cloud {
                if elevenLabsDirect {
                    discovery = scribeCredentialUnresponsive ? "ElevenLabs Keychain is not responding; using on-device speech"
                        : scribeCredentialTask != nil ? "Checking ElevenLabs key…"
                        : elevenLabsKey == nil ? "ElevenLabs not set up; using on-device speech" : "ElevenLabs key available; see Health for connection status"
                } else {
                discovery = credentialUnresponsive
                    ? "Keychain is not responding; using on-device speech"
                    : credentialReadPending ? "Checking Grok key…"
                    : cloudKey == nil ? "Grok not set up; using on-device speech"
                    : "OpenRouter key available; see Health for connection status"
                }
            } else {
                let (value, _) = await Self.systemInspection()
                guard !Task.isCancelled, backend == selected else { return }
                let readiness = LocalSpeechReadiness(availability: value)
                localReadiness = readiness
                discovery = readiness.message
            }
            guard !Task.isCancelled, backend == selected else { return }
            updated?()
        }
    }
    private func valid(_ id: UInt64) -> Bool { admitted == id && !Task.isCancelled }
    func startup(_ generation: UInt64, configuration config: RecoveryConfiguration, context: CleanupContext) {
        recoveryConfiguration = config
        startup(generation, context: context, cleanOneStep: context.cleansOneStep(enabled: config.cleanupEnabled))
    }
    func startup(_ generation: UInt64, context: CleanupContext = CleanupContext(), cleanOneStep: Bool = true) {
        if let admitted { close(admitted) }
        guard !stopped else { return }
        let previousStartup = startupTask
        let previousRecognition = recognitionTask
        admitted = generation
        activeRecoveryConfiguration = recoveryConfiguration
        cleanupContext = context
        effectiveSpeechModel = activeRecoveryConfiguration?.speechModel ?? context.preset?.configuration.speechModel ?? cloud.transcriptionModel
        activeKeyterms = context.vocabulary?.terms ?? keyterms()
        let frozenTerms = activeKeyterms
        preview.keyterms = { frozenTerms }
        let frozenRules = context.vocabulary.map { Dictionary($0.replacements.map { ($0.from, $0.to) }, uniquingKeysWith: { a,_ in a }) } ?? replacements()
        cloud.replacements = { frozenRules }
        cleanupContext.recordingID = UUID()
        cloud.usageRecordingID = cleanupContext.recordingID
        scribe.usageRecordingID = cleanupContext.recordingID
        cleanupContext.oneStep = activeRecoveryConfiguration.map { $0.engine == .oneStep } ?? oneStep
        cloud.cleans = { cleanOneStep }
        lastSpeechCost = nil; lastSpeechModel = nil
        let selected = recordingBackend
        if selected == .cloud, activeRecoveryConfiguration != nil {
            if recordingDirect { readScribeCredential() }
            else { readBackupScribeKey() }
            if selectedCloudKey == nil { startCredentialRead(credentialRead, interactive: false) }
        }
        startupTask = Task { [weak self] in
            guard let self else { return }
            // Keep the handle so a quick release can wait for preparation.
            // A later startup chains behind it only after starting its microphone.
            do {
                guard valid(generation) else { return }
                if selected == .cloud && !speechCredentialReady && !awaitingSpeechCredential {
                    let (availability, _) = await Self.systemInspection()
                    guard valid(generation) else { return }
                    // A passive read already in progress can finish during discovery.
                    guard speechCredentialReady || (availability.assetsInstalled && speechStatus() == .authorized) else {
                        fail(generation, "The speech provider is not set up and on-device speech is not ready; open Mercurius setup")
                        return
                    }
                }
                // This method is called only by an admitted explicit Record gesture.
                if microphoneStatus() == .unknown {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                }
                guard valid(generation) else { return }
                guard microphoneStatus() == .authorized else {
                    fail(generation, "Microphone permission is required; allow it in System Settings")
                    return
                }
                if selected == .apple {
                    if speechStatus() == .unknown {
                        let _: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { continuation in
                            let reply: @Sendable (SFSpeechRecognizerAuthorizationStatus) -> Void = {
                                result in continuation.resume(returning: result)
                            }
                            SFSpeechRecognizer.requestAuthorization(reply)
                        }
                    }
                    guard valid(generation) else { return }
                    guard speechStatus() == .authorized else {
                        fail(generation, "Speech permission is required; allow it in System Settings")
                        return
                    }
                }
                let captureFirst = selected == .apple && retention == .recoverable
                if captureFirst {
                    try audio.prepare()
                    event?(.inputReady(generation))
                    guard valid(generation) else { return }
                }
                // Drain the previous SDK work while the new recording accumulates.
                await previousStartup?.value
                await previousRecognition?.value
                await cleanupTask?.value
                guard valid(generation) else { return }
                if selected == .apple {
                    let wantsPreview = captureFirst && previewEnabled && running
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
                            try await module.start(input) { [weak self] text, final in
                                guard let self, self.valid(generation), self.running, self.previewEnabled else { return }
                                self.preview.report(text, final: final)
                            }
                            guard valid(generation) else { return }
                            liveStarted = running
                        } catch {
                            input.finish()
                            if valid(generation) { audio.setPreviewTap(nil) }
                        }
                    }
                }
                if captureFirst { return }
                try audio.prepare()
                guard valid(generation) else { audio.close(); return }
                event?(.startupCompleted(generation, Availability(frameworkAvailable: true,
                    localeSupported: true, assetsInstalled: true, microphone: .authorized,
                    speech: .authorized), acquiredAdapter: true))
            } catch {
                guard valid(generation) else { return }
                let failure = error as? PreparationFailure ?? PreparationFailure(reason: "Recording setup failed")
                // Only a normal stop may preserve the batch. Cancel and short
                // holds close the session without ever running recognition.
                if retention == .recoverable && (running || pendingAudio != nil) {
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
        guard admitted == generation else { return }
        do {
            if recordingBackend == .apple && retention == .recoverable {
                let input = DictationStream()
                liveInput = input
                audio.setPreviewTap { input.append($0, $1) }
            }
            try audio.start(); running = true
            if liveInput == nil && previewEnabled { audio.setPreviewTap(preview.begin()) }
        }
        catch { fail(generation, "Microphone capture could not start") }
    }
    func poll() {
        guard let admitted, running else { return }
        if audio.durationLimitReached {
            event?(.captureLimitReached(admitted))
            return
        }
        if let error = audio.failure {
            if error == .device, retention == .recoverable {
                event?(.inputChanged(admitted))
                return
            }
            fail(admitted, error == .limit || error == .overflow
                ? "Audio capacity exceeded; recording cancelled without a transcript"
                : "Microphone or audio conversion failed; recording cancelled")
        }
    }
    func finalize(_ generation: UInt64) {
        guard admitted == generation, running else { return }
        running = false
        preview.end()
        if liveInput == nil { audio.setPreviewTap(nil) }
        let batch: AudioBatch
        do { batch = try audio.finish(allowInterruptedInput: retention == .recoverable) }
        catch {
            fail(generation, "Audio capture could not be finalized; no transcript was produced")
            return
        }
        liveInput?.finish()
        if batch.durationLimitReached { event?(.captureLimitReached(generation)) }
        let selected = recordingBackend
        let stoppedAt = ProcessInfo.processInfo.systemUptime
        let context = cleanupContext
        recognizing = generation
        if retention == .recoverable { pendingAudio = batch }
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
                let raw = try await recognize(batch, id: generation, selected: selected)
                audioHighWater = batch.budget.highWater
                guard let engine = lastEngine else { return }
                let facts = Facts(generation: generation, raw: raw, engine: engine,
                    speechMillis: lastSpeechMillis ?? 0, fallback: lastFallbackReason, cleanup: nil,
                    at: ProcessInfo.processInfo.systemUptime, speechCost: engine == .cloud ? lastSpeechCost : nil,
                    speechModel: engine == .cloud ? lastSpeechModel : nil,
                    usageRecordingID: context.recordingID, speechCredits: engine == .cloud && ScribeSpeech.isDirect(lastSpeechModel))
                let left = Policy.finalizationLifetime - Self.deliveryMargin - (ProcessInfo.processInfo.systemUptime - stoppedAt)
                guard let text = await finishRecognized(facts, context: context, budget: left,
                    isCurrent: { self.valid(generation) }) else { return }
                guard text.utf8.count <= Policy.textLimit else {
                    fail(generation, "Result exceeds 256 KiB")
                    return
                }
                event?(.final(generation, text))
            } catch {
                audioHighWater = batch.budget.highWater
                if valid(generation) {
                    // Keep the audio so it can be retried instead of spoken again.
                    var kept = false
                    if !(error is CancellationError) { kept = retainFailedAudio(batch) }
                    let reason = ((error as? PreparationFailure)?.reason ?? lastCloudFailure).map { " (\($0))" } ?? ""
                    let failure = retention == .transient
                        ? "Transcription failed\(reason). Audio was not retained; record the command again."
                        : (recoveryOutbox ?? .shared).problem ?? "Transcription failed\(reason) or exceeded a limit; no final transcript was produced"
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
    // Command audio must never enter ordinary dictation recovery.
    func retainFailedAudio(_ batch: AudioBatch, outbox: AudioOutbox? = nil) -> Bool {
        guard retention == .recoverable, let (wav, lease) = try? NativeAudio.wav(batch) else { return false }
        defer { withExtendedLifetime(lease) {} }
        return (outbox ?? recoveryOutbox ?? .shared).save(wav, configuration: activeRecoveryConfiguration) != nil
    }
    // Tries each planned engine in order. A cloud failure (network, status,
    // timeout, missing key) falls back to installed on-device speech.
    private func recognize(_ batch: AudioBatch, id: UInt64, selected: SpeechBackend) async throws -> String {
        // Capture can start during a cold passive read. Wait only for that
        // existing read, bounded by its watchdog and the finalization deadline.
        while selected == .cloud && !speechCredentialReady && awaitingSpeechCredential {
            try await Task.sleep(for: .milliseconds(20))
            guard valid(id) else { throw CancellationError() }
        }
        let cloudReady = speechCredentialReady
        var fallback: String? = selected == .cloud && !cloudReady ? "Speech provider not set up" : nil
        lastCloudFailure = fallback; cloudBackupNote = nil; scribeBackupFailure = nil
        let began = ProcessInfo.processInfo.systemUptime
        var inspected: SpeechTranscriber?
        return try await RecognitionPlan.run(selected: selected, cloudKey: cloudReady, appleReady: {
            guard valid(id), speechStatus() == .authorized else { return false }
            if analyzer != nil { return true }
            let (availability, module) = await Self.systemInspection()
            inspected = module
            return valid(id) && availability.ready && module != nil
        }) { engine in
            guard valid(id) else { throw CancellationError() }
            do {
                let text = engine == .cloud ? try await recognizeCloud(batch, id: id)
                                            : try await recognizeAppleOnDemand(batch, id: id, inspected: inspected)
                lastEngine = engine
                lastSpeechMillis = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
                lastFallbackReason = fallback ?? cloudBackupNote
                return text
            } catch {
                if engine == .cloud {
                    fallback = Self.describe(error) + (scribeBackupFailure.map { "; ElevenLabs Scribe backup also failed: \($0)" } ?? "")
                    lastCloudFailure = fallback
                }
                throw error
            }
        }
    }
    private func recognizeAppleOnDemand(_ source: AudioBatch, id: UInt64, inspected: SpeechTranscriber?) async throws -> String {
        if analyzer == nil {
            guard valid(id), let inspected else { throw CancellationError() }
            try await prepare(AppleRecognizer(inspected), id: id)
        }
        return try await recognizeApple(source, id: id)
    }
    private func recognizeApple(_ source: AudioBatch, id: UInt64) async throws -> String {
        guard valid(id), let analyzer else { throw CancellationError() }
        var attempt = UsageEvent(recordingID: cleanupContext.recordingID, provider: "apple-local", model: "apple-speech", operation: .speech, charge: 0)
        usage?(attempt)
        defer { if attempt.outcome == .interrupted { attempt.outcome = Task.isCancelled ? .cancelled : .failed }; usage?(attempt) }
        if let input = liveInput, liveStarted, input.covers(source.frames),
           let text = await analyzer.liveResult(within: liveFinishLimit), valid(id), input.drained(source.frames),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            attempt.outcome = .succeeded
            return text
        }
        guard valid(id) else { throw CancellationError() }
        liveInput = nil
        let text = try await analyzer.transcribe(source)
        guard valid(id) else { throw CancellationError() }
        attempt.outcome = .succeeded
        return text
    }

    private func recognizeCloud(_ batch: AudioBatch, id: UInt64) async throws -> String {
        if recordingDirect {
            guard valid(id), let key = elevenLabsKey else { throw CancellationError() }
            scribe.model = activeRecoveryConfiguration.map { ScribeSpeech.model($0.speechModel) } ?? scribeModel
            let text = try await scribe.transcribe(batch, key: key, keyterms: activeKeyterms)
            lastSpeechCost = nil; lastSpeechModel = ScribeSpeech.id(scribe.lastModel)
            return text
        }
        guard valid(id), let key = cloudKey else { throw CancellationError() }
        let began = ProcessInfo.processInfo.systemUptime
        let result: CloudSpeech.Result
        do {
            result = try await cloud.transcribe(batch, key: key, keyterms: activeKeyterms, oneStep: cleanupContext.oneStep, model: effectiveSpeechModel)
        } catch {
            // Every OpenRouter model refused quickly: ElevenLabs Scribe, when its key is saved,
            // gets the same audio while on-device speech still fits the deadline.
            guard let scribeKey = backupScribeKey, valid(id), Self.scribeBacksUp(error, oneStep: cleanupContext.oneStep,
                  elapsed: ProcessInfo.processInfo.systemUptime - began) else { throw error }
            scribe.timeout = CloudSpeech.requestTimeout - (ProcessInfo.processInfo.systemUptime - began)
            defer { scribe.timeout = CloudSpeech.requestTimeout }
            let text: String
            scribe.model = scribeModel
            do { text = try await scribe.transcribe(batch, key: scribeKey, keyterms: activeKeyterms) }
            catch let backup {
                // The audio already went to ElevenLabs, so say so; OpenRouter's reason stays first.
                scribeBackupFailure = Self.describe(backup)
                throw error
            }
            lastSpeechCost = nil; lastSpeechModel = ScribeSpeech.id(scribe.lastModel)
            cloudBackupNote = "\(Self.describe(error)); ElevenLabs Scribe transcribed it (standard retention)"
            return text
        }
        lastSpeechCost = result.costUSD
        lastSpeechModel = cleanupContext.oneStep ? CloudSpeech.oneStepModel : result.model ?? effectiveSpeechModel
        return result.text
    }
    // Keep billing facts before deciding whether this result can still be delivered.
    func finishRecognized(_ recognized: Facts, context: CleanupContext, budget: TimeInterval,
                          isCurrent: () -> Bool) async -> String? {
        var facts = recognized
        facts.dictionaryCorrections = context.vocabulary?.appliedCorrections(in: facts.raw) ?? []
        if retention == .recoverable, isCurrent() {
            event?(.recognizedSpeech(facts.generation, facts.raw, context.vocabulary ?? Vocabulary(terms: [])))
        }
        if isCurrent(), !facts.raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let cleanup {
            // Only an on-device fallback skips AI cleanup; a cloud backup (Scribe) still gets it.
            facts.cleanup = await cleanup(facts.raw, budget, facts.fallback != nil && facts.engine != .cloud, context)
        }
        lastFacts = retention == .recoverable ? facts : nil
        recordedFacts?(facts)
        guard isCurrent() else { return nil }
        return facts.cleanup?.text ?? facts.raw
    }
    // A short, text-free reason for the log: never the response body.
    private static func describe(_ error: Error) -> String {
        switch error {
        case let failure as URLError where failure.code == .timedOut: "Speech provider timed out"
        case is URLError: "Speech provider network error"
        case CloudFailure.accountingUnavailable: "Usage could not be saved. Open Usage & budget before retrying."
        case let CloudFailure.status(code):
            code == 401 ? "Speech provider key rejected (HTTP 401)" : code == 402 ? "Speech provider credit required (HTTP 402)"
                : code == 429 ? "Speech provider rate limited (HTTP 429)" : "Speech provider returned HTTP \(code)"
        case AudioFailure.conversion: "Speech provider returned an unreadable reply"
        case AudioFailure.limit: "Speech provider response too large"
        default: "Speech provider failed"
        }
    }
    private func fail(_ id: UInt64, _ message: String) {
        guard admitted == id else { return }
        audioHighWater = audio.budget.highWater
        event?(.recognitionFailed(id, message))
    }
    func close(_ generation: UInt64) {
        guard admitted == generation else { return }
        admitted = nil
        activeRecoveryConfiguration = nil
        if !needsCloudKey { selectedCloudKey = nil; authorizationPending = false }
        if backend != .cloud || !elevenLabsDirect { elevenLabsKey = nil }
        if backend != .cloud || elevenLabsDirect {
            backupScribeRead?.cancel(); backupScribeRead = nil; backupScribeKey = nil
        }
        preparationFailure = nil
        liveInput?.finish()
        liveInput = nil
        liveStarted = false
        pendingAudio = nil
        running = false
        preview.end()
        // Retain owners until their SDK operation actually returns. A canceled
        // Task is not proof that Apple's non-cancellable work has finished.
        startupTask?.cancel()
        recognitionTask?.cancel()
        cloud.cancel(); scribe.cancel()
        audioHighWater = max(audioHighWater, audio.budget.highWater)
        audio.close()
        if let analyzer {
            retireAnalyzer(analyzer)
        }
        analyzer = nil
    }
    func shutdown() {
        stopped = true
        authorizationPending = false
        credentialWatchdog?.cancel(); credentialWatchdog = nil
        credentialTask?.cancel()
        if let admitted { close(admitted) }
        discoveryTask?.cancel(); discoveryTask = nil
        event = nil; updated = nil
        selectedCloudKey = nil; elevenLabsKey = nil
        scribeCredentialWatchdog?.cancel(); scribeCredentialWatchdog = nil
        scribeCredentialTask?.cancel()
        backupScribeRead?.cancel(); backupScribeRead = nil; backupScribeKey = nil
    }
    var permissionsRevoked: Bool {
        microphoneStatus() == .denied || (recordingBackend == .apple && speechStatus() == .denied)
    }
}

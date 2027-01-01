import AVFoundation
import Speech

// One optional recogniser for the opening seconds. Its only output is a
// replaceable screen draft. It has no finish or batch transcription API.
@MainActor final class QuickPreview {
    typealias Run = @MainActor (Locale, AsyncStream<AnalyzerInput>, @escaping @MainActor (String) -> Void) async throws -> Void
    private let firstWord: Duration
    private let lifetime: Duration
    private let run: Run?
    private var worker: Task<Void, Never>?
    private var progressTimeout: Task<Void, Never>?
    private var accurateAhead: (@MainActor () -> Bool)?
    private var deadline: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var source: DictationStream?
    private var display: (@MainActor (String?) -> Void)?
    private var revision: UInt64 = 0
    private var previous: String?

    // Sustained dual recognition nearly doubled speech-service CPU on the
    // long synthetic sample. Limit the second reader to the first 30 seconds.
    init(firstWord: Duration = .seconds(2), lifetime: Duration = .seconds(30), run: Run? = nil) {
        self.firstWord = firstWord
        self.lifetime = lifetime
        self.run = run
    }

    func start(_ input: DictationStream, locale: Locale,
               accurateAhead: @escaping @MainActor () -> Bool = { false },
               show: @escaping @MainActor (String?) -> Void) {
        guard worker == nil else { return }
        revision &+= 1
        let id = revision
        source = input
        display = show
        self.accurateAhead = accurateAhead
        let stream = input.mirror(limit: 100) { [weak self] in
            if self?.revision == id { self?.stop() }
        }
        progressTimeout = timeout(firstWord)
        deadline = timeout(lifetime)
        let report: @MainActor (String) -> Void = { [weak self] words in
            guard let self, revision == id, !Task.isCancelled else { return }
            guard !words.allSatisfy(\.isWhitespace), words != previous else { return }
            previous = words
            progressTimeout?.cancel()
            progressTimeout = timeout(firstWord, checkProgress: true)
            display?(words)
        }
        worker = Task { [weak self, run] in
            guard !Task.isCancelled else { return }
            do {
                if let run { try await run(locale, stream, report) }
                else { try await self?.recognise(locale, stream, report) }
            } catch { /* The accurate stream is already running. */ }
            if self?.revision == id { self?.stop() }
        }
    }

    // Silence is normal after the first word. Both conditions must hold,
    // whichever arrives last: an expired timer and a longer accurate draft.
    func checkForStall() {
        guard progressTimeout == nil, previous != nil, accurateAhead?() == true else { return }
        stop()
    }

    private func timeout(_ duration: Duration, checkProgress: Bool = false) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, !Task.isCancelled else { return }
            if checkProgress {
                progressTimeout = nil
                checkForStall()
            } else { stop() }
        }
    }

    func stop() {
        guard let worker, let display else { return }
        revision &+= 1
        self.display = nil
        accurateAhead = nil
        previous = nil
        progressTimeout?.cancel(); progressTimeout = nil
        deadline?.cancel(); deadline = nil
        source?.stopMirroring(); source = nil
        worker.cancel()
        let retiring = analyzer
        analyzer = nil
        // Neither finalization nor the next recording waits on the SDK. A
        // stalled cancellation only disables further optional previews.
        Task { [weak self] in
            await retiring?.cancelAndFinishNow()
            await worker.value
            self?.worker = nil
        }
        display(nil)
    }

    private var canRun: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled &&
            ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    private func recognise(_ locale: Locale, _ stream: AsyncStream<AnalyzerInput>,
                           _ report: @escaping @MainActor (String) -> Void) async throws {
        guard canRun else { return }
        var preset = SpeechTranscriber.Preset.transcription
        preset.reportingOptions.formUnion([.volatileResults, .fastResults])
        let module = SpeechTranscriber(locale: locale, preset: preset)
        guard await AssetInventory.status(forModules: [module]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              format.commonFormat == .pcmFormatInt16, format.channelCount == 1,
              format.sampleRate == 16_000 else { return }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [module])
        self.analyzer = analyzer
        try await analyzer.prepareToAnalyze(in: format)
        try Task.checkCancellation()
        try await analyzer.start(inputSequence: stream)
        let draft = LivePreview()
        var transcript = DictationTranscript()
        for try await result in module.results {
            try Task.checkCancellation()
            guard canRun else { return }
            // A blank segment must not erase the tentative tail of a nonempty draft.
            let words = String(result.text.characters)
            guard !words.allSatisfy(\.isWhitespace) else { continue }
            transcript.receive(words, range: result.range, final: result.isFinal,
                               finalizedThrough: result.resultsFinalizationTime) { draft.report($0, final: $1) }
            report(draft.draftText)
        }
    }
}

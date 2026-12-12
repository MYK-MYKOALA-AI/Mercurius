import AppKit
import CursusCore

/// UI only: no capture, device discovery, permissions, file writes or network calls.
/// The coordinator owns the truth. A new snapshot (including generation) is required
/// before an intent is reflected as granted, started, stopped or saved.
@MainActor
final class StudioCompositeControls: NSViewController {
    enum Source: String { case screen = "Selected screen", window = "Selected window" }
    enum Input: String, CaseIterable { case camera = "Camera", microphone = "Microphone", system = "System audio" }
    enum Availability { case off, pending, ready, unavailable }
    enum Phase { case setup, starting, recording, stopping, stopUnconfirmed, finalizing, saved, failed }
    enum Destination { case unset, moviesReady, otherReady }
    enum Shortcut { case absent, verified, conflict }
    struct Channel {
        var availability: Availability = .off
        var gain: Double = 1
        var muted = false
    }
    struct Snapshot {
        var id = UUID() // adapter owns generation; change on invalidation/new session
        var phase: Phase = .setup
        var source: Source?
        /// The selection token and required permissions were revalidated by the adapter.
        var sourceReady = false
        var format: StudioCanvasPreset = .original
        var sourcePixels: CGSize = .zero
        var outputPixels: CGSize = .zero // coordinator supplies writer's locked canvas for this preset
        var geometryReady: Bool {
            Self.matches(format, source: sourcePixels, output: outputPixels)
        }
        /// Input/output sizes are provided by the admission/writer, not sampled from the desktop.
        /// Allow at most two output pixels for even encoder-dimension rounding.
        static func matches(_ format: StudioCanvasPreset, source: CGSize, output: CGSize) -> Bool {
            guard [source.width,source.height,output.width,output.height].allSatisfy({ $0.isFinite && $0 >= 2 }) else { return false }
            let ratio: CGFloat
            switch format {
            case .original: ratio = source.width/source.height
            case .wide16x9: ratio = 16.0/9.0
            case .portrait9x16: ratio = 9.0/16.0
            }
            if let expected = format.presetPixels { return output == CGSize(width:CGFloat(expected.width),height:CGFloat(expected.height)) }
            // Compare against the longer dimension to avoid amplifying rounding on narrow sources.
            return ratio >= 1 ? abs(output.height-output.width/ratio) <= 2 : abs(output.width-output.height*ratio) <= 2
        }
        var camera: Availability = .off
        var microphone = Channel(), system = Channel()
        var cameraName: String?
        var microphoneName: String?
        var viewState: StudioCompositeSessionCoordinator.ViewState?
        var startingView: StudioRecordingView = .screenAndCamera
        var destination: Destination = .unset
        var shortcut: Shortcut = .absent
        var elapsedSeconds = 0
        // Set only from the coordinator’s user-facing status. Never use raw errors or paths.
        var failureDetail: String?
        var savedTakeReady = false
        var enabledInputs: Set<Input> = Set(Input.allCases)
        var allowsCustomFolder = true
        /// Top-left coordinate normalized over the available travel, NOT full canvas.
        var pip = StudioPiPPlacement.corner(.bottomRight)
        var editing: Bool { phase == .setup || phase == .failed || phase == .saved }
        var diagramView: StudioRecordingView {
            guard camera == .ready else {return .screenOnly}
            return editing ? startingView : viewState?.active ?? startingView
        }
        var canMove: Bool {
            camera == .ready && sourceReady && geometryReady && diagramView == .screenAndCamera &&
            (phase == .setup || phase == .recording)
        }
        var canRecord: Bool {
            editing && source != nil && sourceReady && geometryReady && destination != .unset &&
            [camera,microphone.availability,system.availability].allSatisfy { $0 == .off || $0 == .ready }
        }
        mutating func resetSource(preserveDevices:Bool) {
            viewState=nil
            if !preserveDevices {
                camera = .off; microphone = .init()
                cameraName=nil; microphoneName=nil; startingView = .screenAndCamera
            } else {
                // The screen pick installs a new generation. An interrupted device
                // sheet never leaves the next generation permanently waiting.
                if camera == .pending {camera = .off;cameraName=nil}
                if microphone.availability == .pending {microphone = .init();microphoneName=nil}
            }
        }
        func availability(_ i: Input) -> Availability {
            switch i { case .camera: camera; case .microphone: microphone.availability; case .system: system.availability }
        }
    }
    enum Action {
        case chooseSource, changeInput(Input, enabled: Bool), setMute(Input, Bool), setGain(Input, Double)
        case setFormat(StudioCanvasPreset), moveCamera(StudioPiPPlacement), prepareMovies, chooseLocalFolder, createDesktopShortcut
        case openRecordings, record, stop, selectView(StudioRecordingView)
    }
    /// Pass id through to the policy. Stale intents must never mutate a newer session.
    var onAction: ((UUID, Action) -> Bool)?
    private(set) var state = Snapshot()
    private let column = NSStackView()
    private let titleField = NSTextField(labelWithString: "Screen Studio")
    private let stateField = NSTextField(wrappingLabelWithString: "Not recording")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let storage = NSTextField(wrappingLabelWithString: "")
    private let stage = StudioPiPPreviewView(frame:.zero)
    private let framing = NSTextField(wrappingLabelWithString:"")
    private let formatPicker = NSPopUpButton()
    private let viewPicker = StudioRecordingViewPicker()
    private let stopTarget = StudioStopTarget()
    var hasReachablePrimaryControl: Bool {
        // A window behind other apps should not count on focus-to-click delivery.
        guard isViewLoaded,primary.window?.isKeyWindow == true else {stopTarget.invalidate();return false}
        return stopTarget.isReachable(primary)
    }

    static let formats: [StudioCanvasPreset] = [.portrait9x16,.wide16x9,.original]
    static func formatLabel(_ f: StudioCanvasPreset) -> String {
        switch f { case .portrait9x16: "9:16  Short-form"; case .wide16x9: "16:9  Widescreen"; case .original: "Original source ratio" }
    }
    private let source = NSButton(), primary = NSButton(), movies = NSButton(), other = NSButton()
    private let link = NSButton(), reveal = NSButton()
    private let corners = NSPopUpButton()
    private var toggles = [Input:NSButton](), sliders = [Input:NSSlider](), mutes = [Input:NSButton]()
    private static let cornerPlacements: [StudioPiPPlacement] = [.corner(.topLeft),.corner(.topRight),.corner(.bottomLeft),.corner(.bottomRight)]
    private func row(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views); s.orientation = .horizontal; s.alignment = .centerY; s.spacing = 8; return s
    }
    private func button(_ b: NSButton, _ title: String, _ action: Selector) {
        b.title = title; b.bezelStyle = .rounded; b.target = self; b.action = action
        b.setContentHuggingPriority(.required, for: .horizontal)
    }
    override func loadView() {
        let root = NSView(); view = root
        column.orientation = .vertical; column.alignment = .leading; column.spacing = 9
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true
        let page = FlippedView(); scroll.documentView = page
        for v in [scroll,page,column] { v.translatesAutoresizingMaskIntoConstraints = false }
        root.addSubview(scroll); page.addSubview(column)
        NSLayoutConstraint.activate([scroll.topAnchor.constraint(equalTo: root.topAnchor), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            page.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor), column.leadingAnchor.constraint(equalTo: page.leadingAnchor,constant:18),
            column.trailingAnchor.constraint(equalTo: page.trailingAnchor,constant:-18), column.topAnchor.constraint(equalTo: page.topAnchor,constant:16),
            column.bottomAnchor.constraint(equalTo: page.bottomAnchor,constant:-16)])
        titleField.font = .systemFont(ofSize:22,weight:.semibold)
        stateField.font = .monospacedDigitSystemFont(ofSize:12,weight:.semibold)
        stateField.setAccessibilityLabel("Recording status")
        stateField.setContentCompressionResistancePriority(.defaultLow, for:.horizontal)
        column.addArrangedSubview(row([titleField,stateField]))
        button(source,"Choose source…",#selector(pickSource)); column.addArrangedSubview(source)
        formatPicker.addItems(withTitles:Self.formats.map(Self.formatLabel))
        formatPicker.setAccessibilityLabel("Recording format")
        formatPicker.target=self; formatPicker.action = #selector(pickFormat)
        let formatRow = row([NSTextField(labelWithString:"Format"),formatPicker])
        column.addArrangedSubview(formatRow)
        stage.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(stage)
        NSLayoutConstraint.activate([stage.widthAnchor.constraint(equalTo:column.widthAnchor), stage.heightAnchor.constraint(equalToConstant:196)])
        framing.font = .systemFont(ofSize:12); framing.textColor = .secondaryLabelColor
        column.addArrangedSubview(framing); framing.widthAnchor.constraint(equalTo:column.widthAnchor).isActive = true
        stage.onChange = { [weak self] point in self?.move(point) ?? false }
        for input in Input.allCases {
            let toggle = NSButton(checkboxWithTitle:input.rawValue,target:self,action:#selector(toggleInput(_:)))
            toggle.tag = Input.allCases.firstIndex(of:input) ?? 0; toggles[input] = toggle
            if input == .camera {
                corners.addItems(withTitles:["Top left","Top right","Bottom left","Bottom right","Custom position"])
                corners.lastItem?.isEnabled = false; corners.target = self; corners.action = #selector(moveCorner)
                corners.setAccessibilityLabel("Camera inset position")
                column.addArrangedSubview(row([toggle,corners]))
            } else {
                let slider = NSSlider(value:1,minValue:0,maxValue:1,target:self,action:#selector(gain(_:)))
                slider.tag = toggle.tag; slider.isContinuous = true; slider.widthAnchor.constraint(equalToConstant:116).isActive = true
                slider.setAccessibilityLabel(input.rawValue + " volume")
                let mute = NSButton(checkboxWithTitle:"Mute",target:self,action:#selector(mute(_:)))
                mute.tag = toggle.tag; mute.setAccessibilityLabel("Mute " + input.rawValue)
                sliders[input] = slider; mutes[input] = mute
                column.addArrangedSubview(row([toggle,slider,mute]))
            }
        }
        button(movies,"Use Movies folder",#selector(prepareMoviesFolder)); button(other,"Choose folder…",#selector(pickFolder))
        button(link,"Add Desktop shortcut",#selector(makeLink)); button(reveal,"Show in Finder",#selector(openFolder))
        for label in [storage,detail] {
            label.font = .systemFont(ofSize:12); label.textColor = .secondaryLabelColor
        }
        column.addArrangedSubview(storage); column.addArrangedSubview(row([movies,other])); column.addArrangedSubview(row([link,reveal]))
        column.addArrangedSubview(detail)
        column.addArrangedSubview(viewPicker)
        viewPicker.onRequest = { [weak self] id, mode in
            guard let self, self.state.id == id else {return}
            _ = self.send(.selectView(mode))
        }
        for label in [storage,detail] { label.widthAnchor.constraint(equalTo:column.widthAnchor).isActive = true }
        button(primary,"Record",#selector(mainAction)); primary.controlSize = .large
        // No Return key equivalent: the system picker or camera-control Return must not start recording.
        column.addArrangedSubview(primary)
        refresh()
    }
    func render(_ snapshot: Snapshot) {
        let previous = state
        state = snapshot
        guard isViewLoaded else { return }
        if previous.id != snapshot.id || previous.source != snapshot.source || !snapshot.sourceReady {
            stage.clear()
        }
        refresh()
    }
    /// Optional, display-oriented frames only from the adapter's already authorized stream.
    /// No added capture session. Reject old tokens, an unready input and terminal states.
    func updatePreviewFrames(screen: CGImage?, camera: CGImage?, sessionID: UUID) {
        guard isViewLoaded, view.window?.isVisible == true, sessionID == state.id, state.sourceReady, state.geometryReady,
              state.phase == .setup || state.phase == .starting || state.phase == .recording else { return }
        stage.setScreenFrame(screen,sessionID:sessionID)
        stage.setCameraFrame(state.camera == .ready ? camera : nil,sessionID:sessionID)
    }
    override func viewDidDisappear() {
        super.viewDidDisappear()
        stage.clear()
    }
    override func viewWillAppear() { super.viewWillAppear(); refresh() }
    private func refresh() {
        let s = state
        let timer = max(0,min(359999,s.elapsedSeconds))
        let message: String
        switch s.phase {
        case .setup: message = "Not recording"
        case .starting: message = "Starting…"
        case .recording: message = String(format:"Recording  %02d:%02d",timer/60,timer%60)
        case .stopping: message = "Stopping · may still be recording"
        case .stopUnconfirmed: message = "Stop not confirmed"
        case .finalizing: message = "Stopped · verifying file"
        case .saved: message = "Saved"
        case .failed: message = "Save not confirmed"
        }
        stateField.stringValue = message
        source.title = s.source.map { $0.rawValue + " · Change…" } ?? "Choose screen or window…"; source.isEnabled = s.editing
        formatPicker.selectItem(at:Self.formats.firstIndex(of:s.format) ?? 2)
        formatPicker.isEnabled = s.editing
        framing.stringValue = Self.frameDescription(s)
        let cameraOnly = s.sourceReady && s.diagramView == .cameraOnly
        stage.isHidden = cameraOnly // The geometry diagram is not a live camera-only preview.
        if !cameraOnly,s.sourceReady,s.geometryReady,s.phase == .setup || s.phase == .recording || s.phase == .starting {
            let showsInset=s.diagramView == .screenAndCamera
            stage.configure(sessionID:s.id,canvas:s.outputPixels,cameraEnabled:showsInset,placement:s.pip,
                            editable:s.canMove && showsInset,sourceSize:s.sourcePixels,reflectIntentImmediately:s.phase != .recording)
        } else { stage.clear() }
        for i in Input.allCases {
            let a = s.availability(i)
            let name = i == .camera ? s.cameraName : i == .microphone ? s.microphoneName : nil
            toggles[i]?.title = i.rawValue + (a == .pending ? " · choose device" : a == .unavailable ? " · unavailable" : name.map { " · " + $0 } ?? "")
            toggles[i]?.state = a == .off ? .off : .on; toggles[i]?.isEnabled = s.editing && s.enabledInputs.contains(i)
            if i != .camera {
                let channel = i == .microphone ? s.microphone : s.system
                let enabled = a == .ready && (s.editing || s.phase == .recording)
                mutes[i]?.state = channel.muted ? .on : .off; mutes[i]?.isEnabled = enabled
                sliders[i]?.isEnabled = enabled && !channel.muted
                sliders[i]?.doubleValue = Self.unit(channel.gain)
            }
        }
        corners.isEnabled = s.canMove
        corners.selectItem(at: Self.cornerPlacements.firstIndex(of:s.pip) ?? 4)
        let location: String
        switch s.destination {
        case .unset: location = "Choose a local recording folder."
        case .moviesReady: location = "Save to: Movies / Mercurius Recordings"
        case .otherReady: location = "Save to: selected local folder"
        }
        var note = location
        if s.shortcut == .conflict { note += " · Desktop name already in use. Existing item left alone." }
        if s.shortcut == .verified { note += " · Desktop shortcut ready." }
        storage.stringValue = note
        movies.isEnabled = s.editing; other.isEnabled = s.editing && s.allowsCustomFolder
        link.isEnabled = s.editing && s.destination == .moviesReady && s.shortcut == .absent
        reveal.title = s.savedTakeReady ? "Show saved take" : "Show recordings"
        reveal.isEnabled = s.editing && s.destination != .unset
        detail.stringValue = Self.statusDetail(s)
        if s.editing,s.sourceReady,s.camera == .ready {
            viewPicker.renderSetup(session:s.id,chosen:s.startingView)
        } else {
            viewPicker.render(session:s.id,current:s.viewState,cameraAdmitted:s.camera == .ready,recording:s.phase == .recording)
        }
        switch s.phase {
        case .starting: primary.title = "Cancel start"; primary.isEnabled = true
        case .recording: primary.title = "Stop recording"; primary.isEnabled = true
        case .stopUnconfirmed: primary.title = "Retry Stop"; primary.isEnabled = true
        case .stopping,.finalizing: primary.title = message; primary.isEnabled = false
        default: primary.title = "Record"; primary.isEnabled = s.canRecord
        }
    }
    static func statusDetail(_ s: Snapshot) -> String {
        if s.phase == .failed {
            if let failure = s.failureDetail, !failure.isEmpty { return failure }
            return "Save not confirmed. Check your recordings folder before trying again."
        }
        if s.phase == .stopUnconfirmed { return "Recording may still be active. Retry Stop or use the macOS recording control." }
        if s.enabledInputs.isEmpty { return "This preview records the selected screen or window only. No audio or camera." }
        if s.phase == .recording {
            let shown=s.viewState?.active
            let camera = s.camera == .ready ? (shown == .screenOnly ? "Camera active, hidden from video." : "Camera active.") : "Camera off."
            let screen = shown == .cameraOnly ? " Screen active, hidden from video." : " Screen active."
            let mic = s.microphone.availability == .ready ? (s.microphone.muted ? " Mic active, muted in video." : " Mic active.") : " Mic off."
            return camera + screen + mic
        }
        if s.phase == .saved && s.savedTakeReady {
            return "Verified video saved locally. Show saved take to find Recording.mp4."
        }
        if s.editing {
            let camera = s.camera == .ready ? "Camera selected. A view can hide the camera or screen from the video without turning that source off." : "Camera off."
            let mic = s.microphone.availability == .ready ?
                (s.microphone.muted ? " Mic selected, muted in video." : " Mic selected.") : " Mic off."
            let display = s.source == .screen ? " Full-display recording can include notifications and the Stop button." : ""
            return camera + mic + display + " System audio is off."
        }
        return "Only selected inputs are recorded. System audio is off."
    }
    static func unit(_ n: Double) -> Double { n.isFinite ? min(1,max(0,n)) : 0 }
    static func frameDescription(_ s: Snapshot) -> String {
        let format=Self.formatLabel(s.format)
        if s.sourceReady,s.diagramView == .cameraOnly {
            return format + " · Just me. Camera fits within the frame. The selected screen stays active but is not in this view."
        }
        let rule = s.diagramView == .screenAndCamera
            ? "Fit entire source · no screen crop. Camera inset is centre-cropped to its tile."
            : "Fit entire source · no screen crop. No camera inset in this view."
        guard s.sourceReady, s.geometryReady,
              let mapping = StudioPiPLayout.screenMapping(source:s.sourcePixels,into:CGRect(origin:.zero,size:s.outputPixels)) else {
            return "Choose a source to preview the frame. " + rule
        }
        let rect = mapping.destinationRect
        let bars = rect.height < s.outputPixels.height-2 ? "Black bars above and below." :
            rect.width < s.outputPixels.width-2 ? "Black bars on the sides." : "No bars."
        return Self.formatLabel(s.format) + " · " + bars + " " + rule
    }
    @discardableResult private func send(_ a: Action) -> Bool { onAction?(state.id,a) ?? false }
    @discardableResult func requestFormat(_ format: StudioCanvasPreset) -> Bool {
        guard state.editing, format != state.format else { return false }
        return send(.setFormat(format))
    }
    @objc private func pickFormat() {
        let i=formatPicker.indexOfSelectedItem
        if Self.formats.indices.contains(i) { _ = requestFormat(Self.formats[i]) }
        formatPicker.selectItem(at:Self.formats.firstIndex(of:state.format) ?? 2)
    }
    @objc private func pickSource() { if state.editing { send(.chooseSource) } }
    @objc private func prepareMoviesFolder() { if state.editing { send(.prepareMovies) } }
    @objc private func pickFolder() { if state.editing { send(.chooseLocalFolder) } }
    @objc private func makeLink() {
        if state.editing && state.destination == .moviesReady && state.shortcut == .absent { send(.createDesktopShortcut) }
    }
    @objc private func openFolder() { if state.editing && state.destination != .unset { send(.openRecordings) } }
    @objc private func toggleInput(_ b: NSButton) {
        guard state.editing, Input.allCases.indices.contains(b.tag) else { return }
        let i = Input.allCases[b.tag]; let enable = state.availability(i) == .off
        refresh(); send(.changeInput(i, enabled:enable))
    }
    @objc private func mute(_ b: NSButton) {
        guard b.isEnabled, Input.allCases.indices.contains(b.tag) else { return }
        let i = Input.allCases[b.tag]; let m = i == .microphone ? state.microphone.muted : state.system.muted
        send(.setMute(i,!m))
    }
    @objc private func gain(_ slider: NSSlider) {
        guard slider.isEnabled, Input.allCases.indices.contains(slider.tag) else { return }
        send(.setGain(Input.allCases[slider.tag],Self.unit(slider.doubleValue)))
    }
    @discardableResult private func move(_ p: StudioPiPPlacement) -> Bool { state.canMove && send(.moveCamera(p)) }
    @objc private func moveCorner() { if Self.cornerPlacements.indices.contains(corners.indexOfSelectedItem) { move(Self.cornerPlacements[corners.indexOfSelectedItem]) } }
    @objc func mainAction() {
        switch state.phase {
        case .starting,.recording,.stopUnconfirmed: send(.stop)
        default: if state.canRecord { send(.record) }
        }
    }
}

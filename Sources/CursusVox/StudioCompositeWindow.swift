import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import Carbon
import CursusCore
import ScreenCaptureKit

/// Owns a deliberate picker selection and a single foreground recording run.
@MainActor
final class StudioCompositeWindow: NSObject, NSWindowDelegate {
    private let controls = StudioCompositeControls()
    private let stopPanel = StudioStopPanel()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 650),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private var state = StudioCompositeControls.Snapshot()
    private var binding: StudioSelectedScreenBinding?
    private var coordinator: StudioCompositeSessionCoordinator?
    private var folder: StudioRecordingDestination.Location?
    private var customFolder: StudioRecordingDestination.ChosenFolder?
    private var picker: StudioPickerRelay?
    private var pickerID: UUID?
    private var oldConfiguration: SCContentSharingPickerConfiguration?
    private var wasPickerActive = false
    private var elapsedTimer: Timer?
    private let cameraSource = StudioCameraSource()
    private var cameraID: String?, microphoneID: String?, devicePick: UUID?
    private var micDriver: StudioMicrophoneDriver?
    private var savedTake: (url:URL, pin:SafeFolder)?
    private var pendingPlacement: StudioPiPPlacement?
    private var placementTask: Task<Void,Never>?
    private let admission: () -> Bool
    var onStatus: (() -> Void)?
    private(set) var isBusy = false
    var mayBeCapturing: Bool { coordinator?.mayBeCapturing == true }

    init(admission: @escaping () -> Bool) {
        self.admission = admission
        super.init()
        window.title = "Screen Studio · Composer"
        window.contentViewController = controls
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        controls.onAction = { [weak self] id, action in self?.handle(id, action) ?? false }
        state.enabledInputs = [.camera, .microphone]
        controls.render(state)
    }

    func show() { window.makeKeyAndOrderFront(nil) }
    func stop() {
        if isBusy, coordinator?.status == .idle { apply(.cancelled); return }
        if state.phase == .stopUnconfirmed { coordinator?.retryStop() } else { coordinator?.stopAndSave() }
    }
    func interrupt() {
        if isBusy, coordinator?.status == .idle { apply(.cancelled); return }
        if isBusy { coordinator?.cancel() } else { closeSetup() }
    }
    func closeSetup() {
        guard !isBusy else { return }
        clearSelection()
        window.orderOut(nil)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !isBusy }
    func windowWillClose(_ notification: Notification) { clearSelection() }

    private func clearSelection(preserveDevices: Bool = false) {
        releasePicker()
        binding = nil
        devicePick=nil
        if !preserveDevices {cameraID=nil;microphoneID=nil}
        state.resetSource(preserveDevices:preserveDevices)
        state.id = UUID()
        state.source = nil
        state.sourceReady = false
        state.sourcePixels = .zero
        state.outputPixels = .zero
        controls.render(state)
    }

    private func releasePicker() {
        guard let observer = picker else { return }
        let shared = SCContentSharingPicker.shared
        picker = nil
        pickerID = nil
        shared.remove(observer)
        if let oldConfiguration { shared.defaultConfiguration = oldConfiguration }
        oldConfiguration = nil
        shared.isActive = wasPickerActive
    }

    private func chooseSource() {
        guard !isBusy, pickerID == nil else { return }
        // A new screen choice must not quietly undo the user's explicit same-take audio
        // or camera choices. There is still no record until the picker confirms a screen.
        clearSelection(preserveDevices:true)
        let shared = SCContentSharingPicker.shared
        let id = UUID()
        var config = shared.defaultConfiguration
        oldConfiguration = config
        wasPickerActive = shared.isActive
        config.allowedPickerModes = [.singleWindow, .singleDisplay]
        config.allowsChangingSelectedContent = false
        let observer = StudioPickerRelay { [weak self] event in
            guard let self, self.pickerID == id, !self.isBusy, self.window.isVisible else { return }
            self.pickerID = nil
            guard case .selected(let handoff) = event,
                  let selected = StudioSelectedScreenBinding(confirmedPickerFilter: handoff.value) else {
                self.clearSelection(preserveDevices:true)
                return
            }
            self.binding = selected
            switch selected.geometry.source {
            case .window: self.state.source = .window
            case .display: self.state.source = .screen
            }
            self.state.sourceReady = true
            self.updateGeometry()
        }
        picker = observer
        pickerID = id
        shared.defaultConfiguration = config
        shared.add(observer)
        shared.isActive = true
        shared.present()
    }

    private func updateGeometry() {
        if let geometry = binding?.geometry,
           let output = StudioCompositeWriter.encodedSize(format: state.format, sourceWidth: geometry.width, sourceHeight: geometry.height) {
            state.sourcePixels = CGSize(width: geometry.width, height: geometry.height)
            state.outputPixels = CGSize(width: output.width, height: output.height)
        } else {
            state.sourcePixels = .zero
            state.outputPixels = .zero
        }
        controls.render(state)
    }

    private func chooseDevice(_ input:StudioCompositeControls.Input) {
        guard devicePick == nil,input != .system else{return}
        let generation=state.id, ticket=UUID()
        devicePick=ticket
        setDevice(input,id:nil,name:nil,status:.pending)
        Task { [weak self] in
            guard let self else{return}
            let choices:[(id:String,name:String)]
            if input == .camera {
                choices=await cameraSource.listChoicesAfterUserRequestsPicker().map {($0.id,$0.name)}
            } else {
                choices=AVCaptureDevice.DiscoverySession(deviceTypes:[.microphone],mediaType:.audio,
                    position:.unspecified).devices.filter(\.isConnected).map {($0.uniqueID,$0.localizedName)}
            }
            guard devicePick==ticket,state.id==generation,!isBusy,window.isVisible else{return}
            guard !choices.isEmpty else{devicePick=nil;setDevice(input,id:nil,name:nil,status:.unavailable);return}
            let alert=NSAlert()
            alert.messageText="Choose " + input.rawValue.lowercased()
            alert.informativeText="Mercurius will not turn this on until you press Record."
            let menu=NSPopUpButton(frame:NSRect(x:0,y:0,width:280,height:27))
            menu.addItems(withTitles:choices.map(\.name))
            menu.setAccessibilityLabel(alert.messageText)
            alert.accessoryView=menu
            alert.addButton(withTitle:"Use " + input.rawValue.lowercased())
            alert.addButton(withTitle:"Cancel")
            alert.beginSheetModal(for:window) { [weak self] result in
                guard let self,self.devicePick==ticket,self.state.id==generation,!self.isBusy else{return}
                self.devicePick=nil
                let selected=menu.indexOfSelectedItem
                if result == .alertFirstButtonReturn,choices.indices.contains(selected) {
                    let device=choices[selected];self.setDevice(input,id:device.id,name:device.name,status:.ready)
                } else {self.setDevice(input,id:nil,name:nil,status:.off)}
            }
        }
    }

    private func setDevice(_ input:StudioCompositeControls.Input,id:String?,name:String?,status:StudioCompositeControls.Availability) {
        switch input {
        case .camera:
            cameraID=id;state.cameraName=name;state.camera=status
            if status == .ready {state.pip = .corner(.topRight)}
        case .microphone: microphoneID=id;state.microphoneName=name;state.microphone.availability=status
        case .system: return
        }
        controls.render(state)
    }

    private func applyMicFader() {
        guard let f=StudioAudioMix.Fader(gain:Float(state.microphone.gain),muted:state.microphone.muted) else{return}
        micDriver?.setFader(f,sessionID:state.id)
    }

    private func handle(_ id: UUID, _ action: StudioCompositeControls.Action) -> Bool {
        guard state.id == id else { return false }
        if case .stop = action { stop(); return true }
        if case .selectView(let view) = action {
            if !isBusy,state.editing,state.sourceReady,cameraID != nil,devicePick == nil {
                state.startingView=view;controls.render(state);return true
            }
            return coordinator?.requestView(sessionID:id,view) == true
        }
        if case .moveCamera(let position) = action,state.canMove {
            if state.editing {
                state.pip=position;controls.render(state)
            } else {
                guard let coordinator,state.phase == .recording else{return false}
                pendingPlacement=position
                if placementTask == nil {
                    placementTask=Task { [weak self,weak coordinator] in
                        guard let self,let coordinator else{return}
                        defer {
                            if self.state.id==id {self.placementTask=nil;self.pendingPlacement=nil}
                        }
                        while !Task.isCancelled,self.state.id==id,self.state.phase == .recording,
                              self.coordinator === coordinator,let next=self.pendingPlacement {
                            self.pendingPlacement=nil
                            if await coordinator.updatePlacement(sessionID:id,next),
                               !Task.isCancelled,self.state.id==id,self.state.phase == .recording,
                               self.coordinator === coordinator {
                                self.state.pip=next;self.controls.render(self.state)
                            }
                        }
                    }
                }
            }
            return true
        }
        if case .setGain(.microphone,let gain) = action,state.microphone.availability == .ready,
           state.editing || state.phase == .recording {
            state.microphone.gain=StudioCompositeControls.unit(gain);applyMicFader();controls.render(state);return true
        }
        if case .setMute(.microphone,let muted) = action,state.microphone.availability == .ready,
           state.editing || state.phase == .recording {
            state.microphone.muted=muted;applyMicFader();controls.render(state);return true
        }
        guard !isBusy, state.editing, devicePick == nil, pickerID == nil else { return false }
        switch action {
        case .changeInput(let input,let enabled):
            guard state.enabledInputs.contains(input) else{return false}
            if enabled {chooseDevice(input)}
            else {setDevice(input,id:nil,name:nil,status:.off)}
        case .chooseSource: chooseSource()
        case .setFormat(let format): state.format = format; updateGeometry()
        case .prepareMovies, .createDesktopShortcut:
            savedTake=nil;state.savedTakeReady=false
            switch StudioRecordingDestination.prepareForUserAction() {
            case .ready(let location):
                folder = location
                customFolder = nil
                state.destination = .moviesReady
                state.shortcut = .verified
            case .chooseDestination:
                folder = nil
                customFolder = nil
                state.destination = .unset
                state.shortcut = .conflict
            }
            controls.render(state)
        case .chooseLocalFolder:
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.beginSheetModal(for: window) { [weak self] response in
                guard let self, self.state.id == id, !self.isBusy, response == .OK,
                      let url = panel.url, let chosen = StudioRecordingDestination.ChosenFolder(url) else { return }
                self.folder = nil
                self.savedTake=nil;self.state.savedTakeReady=false
                self.customFolder = chosen
                self.state.destination = .otherReady
                self.state.shortcut = .absent
                self.controls.render(self.state)
            }
        case .openRecordings:
            guard let destination = currentDestination() else { return false }
            if let savedTake,
               savedTake.url.deletingLastPathComponent().standardizedFileURL.path == destination.url.standardizedFileURL.path,
               let id=savedTake.pin.identity,
               let same=try? destination.folder.folder(savedTake.url.lastPathComponent,create:false),
               same.identity==id {
                NSWorkspace.shared.activateFileViewerSelecting([savedTake.url])
            } else {
                savedTake=nil;state.savedTakeReady=false;controls.render(state)
                NSWorkspace.shared.open(destination.url)
            }
        case .record: return start()
        default: return false // Unwired inputs must never be treated as granted.
        }
        return true
    }

    private func currentDestination() -> (url: URL, folder: SafeFolder)? {
        if let folder, let pinned = folder.reattestedStorage() { return (folder.folderURL, pinned) }
        if let customFolder, let pinned = customFolder.reattest() { return (customFolder.url, pinned) }
        return nil
    }

    private func start() -> Bool {
        guard admission(), window.isVisible, window.isOnActiveSpace, !window.isMiniaturized,
              !IsSecureEventInputEnabled(), state.canRecord, let binding,
              let destination = currentDestination(), let identity = destination.folder.identity else { return false }
        let expectedParent = destination.folder
        let geometry = binding.geometry
        var plan = StudioCompositePlan(sessionID: state.id)
        _ = plan.chooseSource(geometry.source)
        _ = plan.chooseFormat(state.format)
        let chosenCamera=cameraID,chosenMic=microphoneID
        _ = plan.chooseCamera(chosenCamera);_ = plan.chooseMicrophone(chosenMic)
        _ = plan.setPlacement(state.pip,sessionID:state.id)
        let prepared = plan
        let startingView:StudioRecordingView?=chosenCamera == nil ? nil : state.startingView
        let cam=chosenCamera == nil ? nil : StudioSelectedCameraDriver(source:cameraSource)
        let mic=chosenMic == nil ? nil : StudioMicrophoneDriver()
        micDriver=mic
        let takeDestination:StudioTakeFolder.Destination? = folder.map(StudioTakeFolder.Destination.standard)
            ?? customFolder.map(StudioTakeFolder.Destination.chosen)
        let output = destination.url.appendingPathComponent("Recording-" + state.id.uuidString + ".mp4")
        let run = StudioCompositeSessionCoordinator(
            screen: StudioSelectedScreenDriver(binding: binding,microphone:mic),
            camera:cam,mixedAudio:mic,
            availability: { [weak self] in
                // Source liveness is checked here, storage is reattested by the run watcher.
                guard !IsSecureEventInputEnabled(), self?.binding?.geometry == geometry else { return .init() }
                return .init(sources:[geometry.source],cameras:Set([chosenCamera].compactMap{$0}),
                             microphones:Set([chosenMic].compactMap{$0}))
            },
            visibleStop: { [weak self] in
                guard let self else{return false}
                return self.stopPanel.reachable || self.controls.hasReachablePrimaryControl
            },
            destinationAvailable: { [weak self] in self?.currentDestination()?.folder.identity == identity })
        coordinator = run
        run.onStatus = { [weak self, weak run] status in
            guard let self, let run, self.coordinator === run else { return }
            self.apply(status)
        }
        run.onViewState = { [weak self,weak run] scene in
            guard let self,let run,self.coordinator === run else{return}
            self.state.viewState=scene;self.controls.render(self.state)
        }
        apply(.starting)
        Task { [weak self, weak run] in
            guard let self, let run, self.coordinator === run, self.isBusy else { return }
            do {
                try await run.start(plan: prepared, destination: output, sourceWidth: geometry.width, sourceHeight: geometry.height, expectedParent: expectedParent,
                                    takeDestination:takeDestination,initialView:startingView)
            } catch {
                if self.coordinator === run, run.status == .idle { self.apply(.needsAttention("Recording could not start.")) }
            }
        }
        return true
    }

    private func apply(_ status: StudioCompositeSessionCoordinator.Status) {
        state.failureDetail = nil
        switch status {
        case .idle, .cancelled: state.phase = .setup
        case .starting:
            state.phase = .starting;savedTake=nil;state.savedTakeReady=false
            stopPanel.show(on:window.screen) { [weak self] in self?.stop() }
        case .recording: state.phase = .recording
        case .stopping: state.phase = .stopping
        case .stopUnconfirmed: state.phase = .stopUnconfirmed
        case .finalizing, .verifying: state.phase = .finalizing
        case .saved(let take):
            state.phase = .saved
            if let dest=currentDestination(),take.deletingLastPathComponent().standardizedFileURL.path==dest.url.standardizedFileURL.path,
               take.lastPathComponent=="Take-"+state.id.uuidString,
               let pin=try? dest.folder.folder(take.lastPathComponent,create:false),pin.identity != nil {
                savedTake=(take,pin);state.savedTakeReady=true
            }
        case .needsAttention(let detail): state.phase = .failed; state.failureDetail = detail
        }
        switch state.phase {
        case .recording: stopPanel.updateLabel("Stop recording")
        case .stopUnconfirmed: stopPanel.updateLabel("Retry Stop")
        case .stopping: stopPanel.updateLabel("Stopping…")
        case .starting: break
        default: stopPanel.hide()
        }
        if state.phase == .recording {
            applyMicFader()
            state.elapsedSeconds = 0
            let began = ProcessInfo.processInfo.systemUptime
            elapsedTimer?.invalidate()
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.state.phase == .recording else { return }
                    self.state.elapsedSeconds = Int(ProcessInfo.processInfo.systemUptime - began)
                    self.controls.render(self.state)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            elapsedTimer = timer
        } else {
            elapsedTimer?.invalidate()
            elapsedTimer = nil
        }
        isBusy = !state.editing
        if state.phase != .recording {
            placementTask?.cancel();placementTask=nil;pendingPlacement=nil
        }
        if !isBusy { coordinator = nil;micDriver=nil;clearSelection() }
        controls.render(state)
        onStatus?()
    }
}

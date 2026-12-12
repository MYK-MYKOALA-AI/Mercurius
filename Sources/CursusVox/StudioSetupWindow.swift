import AppKit
import UniformTypeIdentifiers

/// UI only. The controller owns the authorised source/filter, the recorder and
/// writer, and the current operation token. No stream, network or mic is opened here.
@MainActor
final class StudioSetupWindow: NSObject, NSWindowDelegate {
    enum Phase {
        case setup
        case choosingSource
        case starting
        case recording(sinceUptime: TimeInterval)
        case stopping
        case cancelled
        case needsAttention(String)
        case finalising
        /// Only after the writer finishes and the controller verifies this file.
        case saved(URL)
        /// Supply a short user-facing reason; do not include private window metadata.
        case failed(String)
    }

    /// Completion is deliberately controller-driven. Always return to setup (or
    /// failure) on source chooser cancellation. Drop callbacks from stale tokens.
    var onChooseSource: (() -> Void)?
    var onRecord: ((URL) -> Void)?
    var onCancelStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onClose: (() -> Void)?

    private(set) var phase: Phase = .setup
    private let window: NSWindow
    var contentViewForTests: NSView? { window.contentView }
    private let source = NSTextField(labelWithString: "No source selected")
    private let destination = NSTextField(labelWithString: "No file selected")
    private let status = NSTextField(wrappingLabelWithString: "Not recording")
    private let pick = NSButton(title: "Choose screen or window…", target: nil, action: nil)
    private let save = NSButton(title: "Choose file…", target: nil, action: nil)
    private let record = NSButton(title: "Record", target: nil, action: nil)
    private let stop = NSButton(title: "Stop recording", target: nil, action: nil)
    private let reveal = NSButton(title: "Show in Finder", target: nil, action: nil)
    private var hasSource = false
    private var output: URL?
    private var destinationSheet = false
    private var timer: Timer?

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 530, height: 365),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: true)
        super.init()
        window.title = "Screen Studio"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let content = NSView()
        window.contentView = content
        let section: (String) -> NSTextField = { title in
            let field = NSTextField(labelWithString: title)
            field.font = .preferredFont(forTextStyle: .headline)
            return field
        }
        func row(_ label: NSTextField, _ button: NSButton) -> NSStackView {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let line = NSStackView(views: [label, spacer, button])
            line.spacing = 8
            line.alignment = .centerY
            return line
        }
        let sourceRow = row(source, pick)
        let destinationRow = row(destination, save)
        let note = NSTextField(wrappingLabelWithString: "MP4 video only. Microphone, camera and system audio are off. Choose a non-synced folder on a local APFS disk to keep the video on this Mac. iCloud Drive or another sync service may upload it. Stops at about 30 minutes, 2 GB or low storage.")
        note.textColor = .secondaryLabelColor
        status.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let actions = NSStackView(views: [record, stop, reveal])
        actions.spacing = 8
        let stack = NSStackView(views: [
            section("Source"), sourceRow, section("Save recording to"), destinationRow,
            note, status, actions
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
            sourceRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            destinationRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            note.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        window.contentMinSize = NSSize(width: 450, height: 365)
        window.center()
        let buttonActions: [(NSButton, Selector)] = [
            (pick, #selector(chooseSource)), (save, #selector(chooseDestination)),
            (record, #selector(startRecording)), (stop, #selector(stopRecording)),
            (reveal, #selector(showFile))
        ]
        for (button, action) in buttonActions {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        refresh()
    }

    /// Both Fn+R and a visible menu command should call this; never toggle recording.
    func hideSetup() { window.orderOut(nil) }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Selection label is not authority to capture. Set nil on revoked or lost
    /// authorisation; the controller must also shut down any active stream.
    func setSelectedSource(_ title: String?) {
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasSource = !name.isEmpty
        source.stringValue = hasSource ? name : "No source selected"
        source.toolTip = hasSource ? name : nil
        refresh()
    }

    func apply(_ status: StudioScreenEngine.Status, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        switch status {
        case .idle: setSelectedSource(nil); setPhase(.setup)
        case .choosing: setPhase(.choosingSource)
        case .ready: setPhase(.setup)
        case .starting: setPhase(.starting)
        case .recording: setPhase(.recording(sinceUptime: now))
        case .stopping: setPhase(.stopping)
        case .finalizing: setPhase(.finalising)
        case .needsAttention(let reason): setPhase(.needsAttention(reason))
        case .cancelled: setSelectedSource(nil); setPhase(.cancelled)
        case .failed(let reason): setSelectedSource(nil); setPhase(.failed(reason))
        case .saved(let url): setSelectedSource(nil); setPhase(.saved(url))
        }
    }
    func setPhase(_ next: Phase) {
        timer?.invalidate()
        timer = nil
        phase = next
        switch next {
        case .recording:
            let ticker = Timer(timeInterval: 1, target: self, selector: #selector(tick(_:)),
                               userInfo: nil, repeats: true)
            RunLoop.main.add(ticker, forMode: .common)
            timer = ticker
        case .saved(let url):
            output = nil       // Never implicitly record over the previous output.
            destination.stringValue = url.path
            destination.toolTip = url.path
        case .failed, .cancelled:
            output = nil       // A partial file might now exist; choose a new path.
            destination.stringValue = "Choose a new output file"
            destination.toolTip = nil
        default: break
        }
        refresh()
    }

    private var canConfigure: Bool {
        switch phase {
        case .setup, .saved, .failed, .cancelled: return !destinationSheet
        default: return false
        }
    }

    private func refresh() {
        let editable = canConfigure
        pick.isEnabled = editable
        save.isEnabled = editable
        record.isEnabled = editable && hasSource && output != nil
        stop.isHidden = true
        reveal.isHidden = true
        record.isHidden = false
        status.textColor = .labelColor
        switch phase {
        case .setup: status.stringValue = "Not recording"
        case .choosingSource: status.stringValue = "Choosing source · not recording"
        case .starting:
            status.stringValue = "Starting recording…"; record.isHidden = true; stop.isHidden = false
            stop.title = "Cancel start"
        case .recording:
            status.textColor = .systemRed
            record.isHidden = true
            stop.isHidden = false
            stop.title = "Stop recording"
            updateElapsed()
        case .stopping:
            record.isHidden = true; status.stringValue = "Waiting for macOS to stop recording…"; status.textColor = .systemRed
        case .cancelled: status.stringValue = "Start cancelled. No recording was saved."
        case .needsAttention(let reason):
            status.stringValue = reason; status.textColor = .systemOrange
            record.isHidden = true; stop.isHidden = false; stop.title = "Retry Stop"
        case .finalising: record.isHidden = true; status.stringValue = "Recording stopped. Finishing local file…"
        case .saved: status.stringValue = "Saved locally"; reveal.isHidden = false
        case .failed(let reason): status.stringValue = "Recording not completed. " + reason
        }
    }

    @objc private func tick(_ timer: Timer) { updateElapsed() }
    private func updateElapsed() {
        guard case .recording(let since) = phase else { return }
        let seconds = Int(max(0, ProcessInfo.processInfo.systemUptime - since))
        status.stringValue = String(format: "Recording · %02d:%02d:%02d",
                                    seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    @objc private func chooseSource() {
        guard canConfigure, let onChooseSource else { return }
        setPhase(.choosingSource)
        onChooseSource()
    }

    @objc private func chooseDestination() {
        guard canConfigure else { return }
        destinationSheet = true
        refresh()
        let panel = NSSavePanel()
        panel.title = "Save local screen recording"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Screen Recording.mp4"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.destinationSheet = false
            guard self.canConfigure, response == .OK, let url = panel.url else {
                self.refresh(); return
            }
            self.setPhase(.setup)
            // Advisory. The writer must also atomically create without replacement.
            guard !FileManager.default.fileExists(atPath: url.path) else {
                self.output = nil
                self.destination.stringValue = "File already exists. Choose a new name."
                self.destination.toolTip = nil
                self.refresh()
                return
            }
            self.output = url
            self.destination.stringValue = url.path
            self.destination.toolTip = url.path
            self.refresh()
        }
    }

    @objc private func startRecording() {
        guard canConfigure, hasSource, let output, let onRecord else { return }
        setPhase(.starting)
        onRecord(output)
    }
    @objc private func stopRecording() {
        let action: (() -> Void)?
        switch phase {
        case .starting: action = onCancelStart
        case .recording, .needsAttention: action = onStop
        default: return
        }
        guard let action else { return }
        // Disable repeat presses immediately. The engine must stop all inputs
        // before calling .saved or .failed. Never report success from this button.
        setPhase(.stopping)
        action()
    }
    @objc private func showFile() {
        guard case .saved(let url) = phase else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            status.stringValue = "File is no longer at its saved location."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Keep Stop reachable until a separately verified persistent menu-bar
        // stop is wired. Do not silently close the UI around an active capture.
        switch phase {
        case .starting, .recording, .stopping, .finalising, .needsAttention: return false
        default: return !destinationSheet
        }
    }
    func windowWillClose(_ notification: Notification) { onClose?() }

}

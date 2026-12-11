import AppKit
import CursusCore

/// A view switch is a request to the existing take. This view cannot start inputs, change
/// permissions, take global keyboard focus, or report a request as an encoded result.
@MainActor final class StudioRecordingViewPicker: NSView {
    static let modes: [StudioRecordingView] = [.cameraOnly, .screenAndCamera, .screenOnly]
    static func name(_ view: StudioRecordingView) -> String {
        switch view {
        case .cameraOnly: "Just me"
        case .screenAndCamera: "Screen + me"
        case .screenOnly: "Just screen"
        }
    }
    private let buttons = NSSegmentedControl(
        labels: StudioRecordingViewPicker.modes.map { StudioRecordingViewPicker.name($0) },
        trackingMode: .selectOne, target: nil, action: nil)
    private let state = NSTextField(wrappingLabelWithString: "")
    private var sessionID: UUID?
    private var previousActive: StudioRecordingView?
    private var previous: StudioCompositeSessionCoordinator.ViewState?
    private var setupChoice: StudioRecordingView?
    var onRequest: ((UUID, StudioRecordingView) -> Void)?

    init() {
        super.init(frame: .zero)
        buttons.target = self
        buttons.action = #selector(change)
        buttons.segmentStyle = .rounded
        buttons.setAccessibilityLabel("Recording view")
        state.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        state.textColor = .secondaryLabelColor
        let box = NSStackView(views:[buttons,state])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 6
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo:leadingAnchor),
            box.trailingAnchor.constraint(equalTo:trailingAnchor),
            box.topAnchor.constraint(equalTo:topAnchor),
            box.bottomAnchor.constraint(equalTo:bottomAnchor),
            state.widthAnchor.constraint(lessThanOrEqualTo:box.widthAnchor)
        ])
        isHidden = true
    }
    @available(*,unavailable) required init?(coder:NSCoder) { fatalError() }

    /// Hide by default until one opted-in camera and screen are armed for the same take.
    func render(session:UUID?, current:StudioCompositeSessionCoordinator.ViewState?,
                cameraAdmitted:Bool, recording:Bool) {
        if sessionID != session { previousActive=nil }
        sessionID=session
        setupChoice=nil
        previous=current
        isHidden = !recording || !cameraAdmitted || session == nil || current == nil
        buttons.isEnabled = !isHidden
        guard !isHidden,let current else {
            buttons.selectedSegment = -1
            state.stringValue=""
            previousActive=nil
            return
        }
        showCommittedSelection()
        let active=current.active.map(Self.name)
        if current.changing {
            state.stringValue=active.map {"Showing \($0). Switching to \(Self.name(current.requested))…"}
                ?? "Waiting for the first frame · \(Self.name(current.requested))"
        } else {
            state.stringValue="Showing \(active ?? Self.name(current.requested))"
        }
        if previousActive != current.active,let active {
            NSAccessibility.post(element:state,notification:.announcementRequested,userInfo:[
                .announcement:"Recording view: \(active)", .priority:NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }
        previousActive=current.active
    }
    /// A preflight preference only, never describes a committed frame or starts a device.
    func renderSetup(session:UUID,chosen:StudioRecordingView) {
        sessionID=session;setupChoice=chosen;previous=nil;previousActive=nil
        isHidden=false;buttons.isEnabled=true
        state.stringValue="Starts with " + Self.name(chosen) + ". Choose before Record."
        showCommittedSelection()
    }
    private func showCommittedSelection() {
        buttons.selectedSegment = (setupChoice ?? previous?.active).flatMap { Self.modes.firstIndex(of:$0) } ?? -1
    }
    @objc private func change() {
        let index=buttons.selectedSegment
        showCommittedSelection()
        guard !isHidden,buttons.isEnabled,let sessionID,Self.modes.indices.contains(index) else{return}
        onRequest?(sessionID,Self.modes[index])
    }
}

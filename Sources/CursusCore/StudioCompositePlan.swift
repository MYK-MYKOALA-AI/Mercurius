import Foundation

public enum StudioCompositeSource: Equatable, Hashable, Sendable {
    case window(UInt32), display(UInt32)
    fileprivate var valid: Bool {
        switch self { case .window(let id), .display(let id): id != 0 }
    }
}

/// Top-left within available travel (canvas minus overlay); (1,1) keeps it fully inside.
public struct StudioPiPPlacement: Equatable, Sendable {
    public enum Corner: Sendable { case topLeft, topRight, bottomLeft, bottomRight }
    public let x: Double
    public let y: Double
    public init(x: Double, y: Double) {
        func unit(_ v: Double) -> Double { v.isFinite ? min(1, max(0, v)) : 0 }
        self.x = unit(x); self.y = unit(y)
    }
    public static func corner(_ c: Corner) -> Self {
        switch c {
        case .topLeft: Self(x: 0, y: 0)
        case .topRight: Self(x: 1, y: 0)
        case .bottomLeft: Self(x: 0, y: 1)
        case .bottomRight: Self(x: 1, y: 1)
        }
    }
}

/// Actual available AND permitted sources. Unscopable system audio must not be offered.
public struct StudioCompositeAvailability: Equatable, Sendable {
    public var sources: Set<StudioCompositeSource>
    public var cameras: Set<String>
    public var microphones: Set<String>
    public var systemAudioSources: Set<StudioCompositeSource>
    public init(sources: Set<StudioCompositeSource> = [], cameras: Set<String> = [],
                microphones: Set<String> = [], systemAudioSources: Set<StudioCompositeSource> = []) {
        self.sources = sources; self.cameras = cameras
        self.microphones = microphones; self.systemAudioSources = systemAudioSources
    }
}

/// Exactly one local artifact per run. Presets use aspect-fit with matte padding, never crop.
public enum StudioCanvasPreset: Equatable, Sendable {
    case original, wide16x9, portrait9x16
    public var presetPixels: (width: Int, height: Int)? {
        switch self {
        case .original: nil
        case .wide16x9: (1920, 1080)
        case .portrait9x16: (1080, 1920)
        }
    }
}

public struct StudioCompositeInputs: Equatable, Sendable {
    public let sessionID: UUID
    public let source: StudioCompositeSource
    public let cameraID: String?
    public let microphoneID: String?
    public let systemAudio: Bool
    public let format: StudioCanvasPreset
    public let placement: StudioPiPPlacement
}

/// Pure commands, no permission requests, device lookup, capture, or persistence.
/// Allocate exactly once per deliberate run; serialize transitions with adapter callbacks.
public struct StudioCompositePlan: Sendable {
    public enum Phase: Equatable, Sendable { case configuring, starting, recording, stopping, ended }
    public let sessionID: UUID
    public private(set) var phase: Phase = .configuring
    public private(set) var source: StudioCompositeSource?
    public private(set) var cameraID: String?
    public private(set) var microphoneID: String?
    public private(set) var systemAudio = false
    public private(set) var format: StudioCanvasPreset = .original
    public private(set) var placement: StudioPiPPlacement = .corner(.bottomRight)
    public init(sessionID: UUID) { self.sessionID = sessionID }

    @discardableResult public mutating func chooseSource(_ value: StudioCompositeSource?) -> Bool {
        guard phase == .configuring else { return false }
        guard value?.valid != false else { source = nil; systemAudio = false; return false }
        if source != value { systemAudio = false }
        source = value
        return true
    }
    @discardableResult public mutating func chooseFormat(_ value: StudioCanvasPreset) -> Bool {
        guard phase == .configuring else { return false }
        format = value
        return true
    }
    private static func validDevice(_ id: String?) -> Bool {
        id.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? true
    }
    @discardableResult public mutating func chooseCamera(_ deviceID: String?) -> Bool {
        guard phase == .configuring else { return false }
        guard Self.validDevice(deviceID) else { cameraID = nil; return false }
        cameraID = deviceID; return true
    }
    @discardableResult public mutating func chooseMicrophone(_ deviceID: String?) -> Bool {
        guard phase == .configuring else { return false }
        guard Self.validDevice(deviceID) else { microphoneID = nil; return false }
        microphoneID = deviceID; return true
    }
    @discardableResult public mutating func chooseSystemAudio(_ enabled: Bool) -> Bool {
        guard phase == .configuring, !enabled || source != nil else { return false }
        systemAudio = enabled; return true
    }
    /// Moving an already opted-in camera never starts a camera or selects a new one.
    @discardableResult public mutating func setPlacement(_ value: StudioPiPPlacement, sessionID id: UUID) -> Bool {
        guard id == sessionID, cameraID != nil, phase == .configuring || phase == .recording else { return false }
        placement = value; return true
    }
    private func eligible(_ a: StudioCompositeAvailability, visibleStop: Bool) -> Bool {
        guard visibleStop, let source, source.valid, a.sources.contains(source) else { return false }
        if let cameraID, !a.cameras.contains(cameraID) { return false }
        if let microphoneID, !a.microphones.contains(microphoneID) { return false }
        return !systemAudio || a.systemAudioSources.contains(source)
    }
    public mutating func begin(sessionID id: UUID, available: StudioCompositeAvailability,
                               visibleStop: Bool) -> StudioCompositeInputs? {
        guard id == sessionID, phase == .configuring, eligible(available, visibleStop: visibleStop),
              let source else { return nil }
        phase = .starting
        return .init(sessionID: id, source: source, cameraID: cameraID, microphoneID: microphoneID,
                     systemAudio: systemAudio, format: format, placement: placement)
    }
    @discardableResult public mutating func didStart(sessionID id: UUID) -> Bool {
        guard id == sessionID, phase == .starting else { return false }
        phase = .recording; return true
    }
    @discardableResult public mutating func requestStop(sessionID id: UUID) -> Bool {
        guard id == sessionID, phase == .starting || phase == .recording else { return false }
        phase = .stopping; return true
    }
    /// Revoke the whole graph once: no fallback, invisible recording or automatic resume.
    @discardableResult public mutating func reconcile(sessionID id: UUID, available: StudioCompositeAvailability,
                                                       visibleStop: Bool) -> Bool {
        guard !eligible(available, visibleStop: visibleStop) else { return false }
        return requestStop(sessionID: id)
    }
    /// Real native stop or definitive start failure, not proof of a saved file.
    @discardableResult public mutating func didStop(sessionID id: UUID) -> Bool {
        guard id == sessionID, phase == .starting || phase == .recording || phase == .stopping else { return false }
        phase = .ended; return true
    }
}

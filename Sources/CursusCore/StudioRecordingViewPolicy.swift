import Foundation

/// Output composition only. Hiding a source changes pixels, not that input's capture permissions
/// or running state. Microphone, system audio, source devices and the take clock never change here.
public enum StudioRecordingView: CaseIterable, Equatable, Sendable {
    case screenOnly, screenAndCamera, cameraOnly

    public var includesScreen: Bool { self != .cameraOnly }
    public var includesCamera: Bool { self != .screenOnly }
}

/// Serialize calls on the recording coordinator. One intent, one in-flight encoder attempt,
/// one last successful append. No scene list, event backlog, timeouts, device or filesystem APIs.
public struct StudioRecordingViewPolicy: Sendable {
    public struct Frame: Equatable, Sendable {
        public let sessionID: UUID, view: StudioRecordingView, frameIndex: Int64, generation: UInt64
        fileprivate let instance: UUID, attempt: UInt64
    }

    public let inputs: StudioCompositeInputs
    public private(set) var requested: StudioRecordingView
    public private(set) var committed: Frame?
    public private(set) var stopped = false
    public var changePending: Bool {
        !stopped && (committed?.view != requested || inFlight.map { $0.view != requested } == true)
    }

    private let instance = UUID()
    private var generation: UInt64 = 0, attempt: UInt64 = 0
    private var inFlight: Frame?
    private var lastAttemptedOrdinal: Int64?

    public init(inputs: StudioCompositeInputs) {
        self.inputs=inputs
        requested=inputs.cameraID == nil ? .screenOnly : .screenAndCamera
    }

    /// Valid wishes supersede each other, including before frame zero. A refused request does
    /// not clear a valid pending request or silently fall back to a different source/view.
    @discardableResult
    public mutating func request(_ view: StudioRecordingView, sessionID: UUID) -> Bool {
        guard accepts(sessionID), !view.includesCamera || inputs.cameraID != nil else { return false }
        guard requested != view else { return true }
        guard generation < UInt64.max else { return false }
        generation += 1; requested=view
        return true
    }

    /// Reserve exactly the view which the writer will attempt to encode. Pass a strictly
    /// increasing OUTPUT frame ordinal, not any camera/device timestamp. Do not reserve again
    /// until the writer acknowledged appending or definitely did not append the prior frame.
    public mutating func candidate(sessionID: UUID, frameIndex: Int64) -> Frame? {
        guard accepts(sessionID), frameIndex >= 0, inFlight == nil,
              lastAttemptedOrdinal.map({frameIndex >= $0}) ?? true,
              committed.map({frameIndex > $0.frameIndex}) ?? true, attempt < UInt64.max else { return nil }
        attempt += 1
        let f=Frame(sessionID:sessionID,view:requested,frameIndex:frameIndex,generation:generation,
                    instance:instance,attempt:attempt)
        inFlight=f; lastAttemptedOrdinal=frameIndex
        return f
    }

    /// Only after a positive append for these exact pixels. If a subsequent intent arrived
    /// while encoding A, A is still what actually appeared. B remains pending for the next tick.
    @discardableResult
    public mutating func didAppend(_ frame:Frame, sessionID:UUID) -> Bool {
        guard accepts(sessionID), inFlight == frame else { return false }
        inFlight=nil; committed=frame
        return true
    }

    /// Backpressure or a definite non-append may retry the same ordinal using the latest intent.
    /// Never call this for an unknown writer result; abort the take rather than guessing.
    @discardableResult
    public mutating func didNotAppend(_ frame:Frame, sessionID:UUID) -> Bool {
        guard accepts(sessionID), inFlight == frame else { return false }
        inFlight=nil
        return true
    }

    /// Stops further selections and invalidates any in-flight receipt, never synthesizing a
    /// final frame. The coordinator retains responsibility for actual writer drain and file proof.
    @discardableResult
    public mutating func stop(sessionID:UUID) -> Bool {
        guard sessionID==inputs.sessionID else {return false}
        stopped=true;inFlight=nil
        return true
    }
    private func accepts(_ id:UUID)->Bool { !stopped && id==inputs.sessionID }
}

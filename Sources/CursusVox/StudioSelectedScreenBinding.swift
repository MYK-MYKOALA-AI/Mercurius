import CoreGraphics
import CoreMedia
import CoreVideo
import CursusCore
import ScreenCaptureKit

/// A window or display that the macOS picker already admitted. Creating a
/// binding never lists the desktop, requests permission or starts a stream.
struct StudioSelectedScreenGeometry: Equatable, Sendable {
    enum Style: Sendable { case window, display, unsupported }
    let source: StudioCompositeSource
    let width: Int
    let height: Int

    static func validate(style: Style, windowIDs: [UInt32], displayIDs: [UInt32],
                         size: CGSize, pointPixelScale: Double) -> Self? {
        let source: StudioCompositeSource
        switch style {
        case .window:
            guard windowIDs.count == 1, let id = windowIDs.first, id != 0 else { return nil }
            source = .window(id)
        case .display:
            guard displayIDs.count == 1, let id = displayIDs.first, id != 0 else { return nil }
            source = .display(id)
        case .unsupported: return nil
        }

        let rawWidth = Double(size.width) * pointPixelScale
        let rawHeight = Double(size.height) * pointPixelScale
        guard pointPixelScale.isFinite, pointPixelScale > 0,
              rawWidth.isFinite, rawHeight.isFinite, rawWidth >= 2, rawHeight >= 2,
              rawWidth <= 32768, rawHeight <= 32768 else { return nil }
        // Bounded source buffers; preserve the chosen window/display aspect.
        let scale = min(1, 1920 / max(rawWidth, rawHeight),
                        (Double(1920 * 1080) / (rawWidth * rawHeight)).squareRoot())
        let evenWidth = Int(rawWidth * scale / 2) * 2
        let evenHeight = Int(rawHeight * scale / 2) * 2
        guard evenWidth >= 2, evenHeight >= 2 else { return nil }
        return .init(source: source, width: evenWidth, height: evenHeight)
    }
}

@MainActor
struct StudioSelectedScreenBinding {
    let filter: SCContentFilter
    let geometry: StudioSelectedScreenGeometry

    /// Accept only the filter returned by the user's deliberate native picker.
    init?(confirmedPickerFilter filter: SCContentFilter) {
        guard let geometry = Self.geometry(of: filter) else { return nil }
        self.filter = filter
        self.geometry = geometry
    }

    private static func geometry(of filter: SCContentFilter) -> StudioSelectedScreenGeometry? {
        let style: StudioSelectedScreenGeometry.Style
        switch filter.style {
        case .window: style = .window
        case .display: style = .display
        default: style = .unsupported
        }
        return .validate(style: style, windowIDs: filter.includedWindows.map(\.windowID),
                         displayIDs: filter.includedDisplays.map(\.displayID),
                         size: filter.contentRect.size, pointPixelScale: Double(filter.pointPixelScale))
    }

    /// The silent path is deliberately separate from optional audio admission.
    /// The caller must still use this exact filter and the run's visible Stop.
    func silentConfiguration(for inputs: StudioCompositeInputs) -> SCStreamConfiguration? {
        guard inputs.microphoneID == nil else { return nil }
        return baseConfiguration(for: inputs)
    }

    // Start silent, always. Only the already-armed matching microphone driver may enable its UID.
    func configuration(for inputs: StudioCompositeInputs, microphone: StudioMicrophoneDriver?) throws -> SCStreamConfiguration {
        guard let configuration = baseConfiguration(for: inputs) else { throw StudioScreenInputError.mismatchedSource }
        if inputs.microphoneID != nil {
            guard let microphone else { throw StudioScreenInputError.mismatchedSource }
            try microphone.configure(configuration, inputs: inputs)
        }
        return configuration
    }

    private func baseConfiguration(for inputs: StudioCompositeInputs) -> SCStreamConfiguration? {
        guard inputs.source == geometry.source, Self.geometry(of: filter) == geometry, !inputs.systemAudio else { return nil }
        let configuration = SCStreamConfiguration()
        configuration.width = geometry.width
        configuration.height = geometry.height
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 5
        configuration.capturesAudio = false
        configuration.captureMicrophone = false
        return configuration
    }
}

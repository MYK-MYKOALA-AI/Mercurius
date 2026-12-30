import AppKit
import Testing
import Vision
@testable import CursusVox

@Suite struct ScreenOCRTests {
    let frame = CGRect(x: 10, y: 20, width: 800, height: 600)
    func window(_ id: UInt32, pid: pid_t = 7, title: String = "Doc", frame: CGRect? = nil) -> ScreenOCR.Candidate {
        .init(id: id, pid: pid, title: title, frame: frame ?? self.frame)
    }
    @Test func onlyTheOneMatchingWindowIsRead() {
        #expect(ScreenOCR.match([window(1), window(2, pid: 8)], pid: 7, title: "Doc", frame: frame) == 1)
        #expect(ScreenOCR.match([window(1, title: "Renamed")], pid: 7, title: "Doc", frame: frame) == 1)
        #expect(ScreenOCR.match([window(1), window(2, title: "Private")], pid: 7, title: "Doc", frame: frame) == 1)
        #expect(ScreenOCR.match([window(1), window(2)], pid: 7, title: "Doc", frame: frame) == nil)
        #expect(ScreenOCR.match([window(1, title: "A"), window(2, title: "B")], pid: 7, title: "Doc", frame: frame) == nil)
        #expect(ScreenOCR.match([window(1, frame: frame.offsetBy(dx: 40, dy: 0))], pid: 7, title: "Doc", frame: frame) == nil)
        #expect(ScreenOCR.match([], pid: 7, title: "Doc", frame: frame) == nil)
    }
    @Test func thinTextIsReplacedOnlyByClearlyMore() {
        #expect(ScreenOCR.prefers(ocrWords: 40, over: 5))
        #expect(!ScreenOCR.prefers(ocrWords: 24, over: 15))
        #expect(!ScreenOCR.prefers(ocrWords: 19, over: 0))
        #expect(ScreenOCR.prefers(ocrWords: 20, over: 0))
    }
    @Test func linesBecomeCleanText() {
        #expect(ScreenOCR.markdown(lines: ["  Hello ", "", "world"]) == "Hello\nworld")
    }
    @Test func languageDetectionKeepsSupportedPreferencesAndEnglish() throws {
        let request = ScreenOCR.recognitionRequest(preferred: ["zz-ZZ", "de_AT", "de-DE", "en_AU"])
        let supported = try request.supportedRecognitionLanguages()
        #expect(request.automaticallyDetectsLanguage)
        #expect(request.recognitionLanguages.allSatisfy { supported.contains($0) })
        #expect(request.recognitionLanguages.contains { $0.hasPrefix("en") })
        if supported.contains(where: { $0.hasPrefix("de") }) {
            #expect(request.recognitionLanguages.first?.hasPrefix("de") == true)
            #expect(request.recognitionLanguages.filter { $0.hasPrefix("de") }.count == 1)
        }
    }

    @Test(arguments: [("en", "Invoice total 4250 dollars", "Invoice"),
                      ("de", "Grüne Häuser 4250", "Häuser"),
                      ("ja", "日本語の資料 4250", "日本語")])
    func textInAnImageIsRecognised(language: String, source: String, expected: String) throws {
        let supported = try ScreenOCR.recognitionRequest(preferred: [language]).supportedRecognitionLanguages()
        guard supported.contains(where: { $0.hasPrefix(language) }) else { return }
        let size = NSSize(width: 900, height: 200)
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
                                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
        (source as NSString).draw(at: NSPoint(x: 30, y: 120), withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let image = try #require(bitmap.cgImage)
        let text = ScreenOCR.markdown(lines: ScreenOCR.recognise(image, preferred: [language]))
        #expect(text.contains(expected)); #expect(text.contains("4250"))
        if let dir = ProcessInfo.processInfo.environment["CURSUS_RENDER_UI"],
           let stage = ProcessInfo.processInfo.environment["CURSUS_RENDER_STAGE"] {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            ("OCR → " + text as NSString).draw(at: NSPoint(x: 30, y: 30),
                withAttributes: [.font: NSFont.systemFont(ofSize: 32), .foregroundColor: NSColor.darkGray])
            NSGraphicsContext.restoreGraphicsState()
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent(stage + "-" + language + ".png"))
        }
    }
}

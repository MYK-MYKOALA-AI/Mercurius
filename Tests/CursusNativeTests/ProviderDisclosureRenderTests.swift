import AppKit
import Testing
import WebKit

// Offscreen disclosure only. No analytics, remote assets or navigation.
@MainActor @Test func renderProviderDisclosureForReview() async throws {
    guard let directory = ProcessInfo.processInfo.environment["CURSUS_CREDENTIAL_RENDER"] else { return }
    _ = NSApplication.shared
    let site = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("apps/web")
    let html = try String(contentsOf: site.appendingPathComponent("index.html"), encoding: .utf8)
    let start = try #require(html.range(of: "<section class=\"processing "))
    let end = try #require(html[start.upperBound...].range(of: "</section>"))
    let style = try String(contentsOf: site.appendingPathComponent("styles.css"), encoding: .utf8)
    let block = "<style>\(style)</style>" + html[start.lowerBound..<end.upperBound]
    for (name, width, height) in [("desktop", 1280, 680), ("phone", 390, 1100)] {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: config)
        view.loadHTMLString(block, baseURL: site.appendingPathComponent("index.html"))
        for _ in 0..<200 where view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!view.isLoading)
        let image = try await view.takeSnapshot(configuration: nil)
        let data = try #require(image.tiffRepresentation)
        let png = try #require(NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("disclosure-\(name).png"))
    }
}

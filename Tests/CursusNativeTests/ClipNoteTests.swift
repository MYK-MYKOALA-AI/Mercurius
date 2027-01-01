import Foundation
import ApplicationServices
import Testing
@testable import CursusVox

@Test func looseOldNotesExpireButFoldersStay() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Clips"), withIntermediateDirectories: true)
    let old = root.appendingPathComponent("old.md"), fresh = root.appendingPathComponent("fresh.md")
    let kept = root.appendingPathComponent("Clips/kept.md")
    for file in [old, fresh, kept] { try "x".write(to: file, atomically: true, encoding: .utf8) }
    let past = Date().addingTimeInterval(-ClipsVault.lifetime - 60)
    try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: old.path)
    try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: kept.path)
    ClipsVault.purge(in: root)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(FileManager.default.fileExists(atPath: fresh.path))
    #expect(FileManager.default.fileExists(atPath: kept.path))
}

@Test func purgeNeverRemovesFolders() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("archive.md", isDirectory: true)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("Saved"), withIntermediateDirectories: true)
    try "keep".write(to: folder.appendingPathComponent("Saved/x.md"), atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ClipsVault.lifetime - 60)],
                                          ofItemAtPath: folder.path)
    ClipsVault.purge(in: root)
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Saved/x.md").path))
}

// Every word read is kept, in a note with its properties.
@MainActor @Test func screenTextBecomesAFullNote() {
    let seen = ScreenText.Capture(title: "Koala \"facts\" - Wikipedia", url: "https://en.wikipedia.org/wiki/Koala",
                                  blocks: [.heading("Koala"), .line("The koala is an arboreal herbivorous marsupial."), .line("<b>not html</b> & more")])
    #expect(seen.words == 12)
    #expect(seen.text == "# Koala\nThe koala is an arboreal herbivorous marsupial.\n<b>not html</b> & more")
    let note = seen.note(url: seen.url!, now: Date(timeIntervalSince1970: 0))
    #expect(note.markdown.hasPrefix("---\ntitle: \"Koala \\\"facts\\\" - Wikipedia\"\nsource: \"https://en.wikipedia.org/wiki/Koala\"\nsite: \"en.wikipedia.org\"\nclipped: 1970-01-01T00:00:00Z\ntags:\n  - clippings\n---\n"))
    #expect(note.markdown.contains("## Koala\n\nThe koala is an arboreal herbivorous marsupial.\n\n<b>not html</b> & more"))
    #expect(note.title == "Koala \"facts\" - Wikipedia")
}

// Fn+T in a non-browser app: site is the app name, source is app://bundle, headings stay structured.
@MainActor @Test func windowClipNoteUsesAppSiteAndHeadings() {
    #expect(ScreenText.clipSource(url: nil, bundleID: "com.apple.Notes") == "app://com.apple.Notes")
    #expect(ScreenText.clipSource(url: "https://docs.example/x", bundleID: "com.apple.Notes") == "https://docs.example/x")
    let seen = ScreenText.Capture(title: "Shopping list", url: nil,
                                  blocks: [.heading("Groceries"), .line("Milk and eggs"), .heading("Other"), .line("Batteries")])
    let note = seen.note(site: "Notes", bundleID: "com.apple.Notes", now: Date(timeIntervalSince1970: 0))
    #expect(note.markdown.contains("source: \"app://com.apple.Notes\""))
    #expect(note.markdown.contains("site: \"Notes\""))
    #expect(note.markdown.contains("## Groceries\n\nMilk and eggs\n\n## Other\n\nBatteries"))
    let draft = ClipDraft(note: note)
    #expect(draft.title == "Shopping list")
    #expect(draft.site == "Notes")
    #expect(draft.source == "app://com.apple.Notes")
    #expect(draft.body.contains("## Groceries"))
}

// YouTube clips: only real video pages qualify; captions render with timestamps.
@Test func youTubeTranscriptsComeOnlyFromVideoPages() {
    #expect(YouTubeTranscript.videoID("https://www.youtube.com/watch?v=jNQXAC9IVRw&t=4") == "jNQXAC9IVRw")
    #expect(YouTubeTranscript.videoID("https://youtu.be/jNQXAC9IVRw") == "jNQXAC9IVRw")
    #expect(YouTubeTranscript.videoID("https://www.youtube.com/shorts/jNQXAC9IVRw") == "jNQXAC9IVRw")
    #expect(YouTubeTranscript.videoID("https://youtube.com.evil.example/watch?v=jNQXAC9IVRw") == nil)
    #expect(YouTubeTranscript.videoID("https://www.youtube.com/results?search_query=koala") == nil)
    #expect(YouTubeTranscript.videoID("https://www.youtube.com/watch?v=../../etc") == nil)
    let json3 = Data(#"{"events":[{"tStartMs":1200,"segs":[{"utf8":"All right,"},{"utf8":" so here we are"}]},{"tStartMs":5000,"segs":[{"utf8":"\n"}]},{"tStartMs":3725000,"segs":[{"utf8":"the end"}]}]}"#.utf8)
    let lines = YouTubeTranscript.parse(json3: json3)
    #expect(lines == [.init(seconds: 1, text: "All right, so here we are"), .init(seconds: 3725, text: "the end")])
    #expect(YouTubeTranscript.render(lines ?? []) == "[0:01] All right, so here we are\n[1:02:05] the end")
    let root: [String: Any] = ["captions": ["playerCaptionsTracklistRenderer": ["captionTracks": [
        ["languageCode": "de", "baseUrl": "https://www.youtube.com/de"],
        ["languageCode": "en", "kind": "asr", "baseUrl": "https://www.youtube.com/asr"],
        ["languageCode": "en", "baseUrl": "https://www.youtube.com/en"]]]]]
    #expect(YouTubeTranscript.chooseTrack(root) == "https://www.youtube.com/en")
}

// Live check against YouTube (opt-in: CURSUS_LIVE_YOUTUBE=1); never runs in the normal suite.
@Test(.enabled(if: ProcessInfo.processInfo.environment["CURSUS_LIVE_YOUTUBE"] == "1"))
func liveYouTubeTranscript() async {
    for (address, minimum) in [("https://www.youtube.com/watch?v=dQw4w9WgXcQ", 300), ("https://youtu.be/jNQXAC9IVRw", 20)] {
        let fetched = await YouTubeTranscript.fetch(id: YouTubeTranscript.videoID(address) ?? "") ?? []
        let lines = YouTubeTranscript.render(fetched).split(separator: "\n").filter { $0.hasPrefix("[") }
        let words = lines.reduce(0) { $0 + $1.split(separator: " ").count - 1 }
        print("LIVE-YOUTUBE \(address.suffix(11)) lines=\(lines.count) words=\(words)")
        #expect(words >= minimum, "\(address)")
    }
}

// Google Docs: only document pages, and only a menus-sized capture, get the screen-reader hint.
@Test func googleDocsHintOnlyForThinDocsCaptures() {
    #expect(GoogleDocs.isDocument("https://docs.google.com/document/d/abc/edit"))
    #expect(GoogleDocs.isDocument("https://docs.google.com/spreadsheets/d/abc/edit"))
    #expect(!GoogleDocs.isDocument("https://docs.google.com.evil.example/document/d/abc"))
    #expect(!GoogleDocs.isDocument("https://drive.google.com/drive/my-drive"))
    #expect(GoogleDocs.hidesText(url: "https://docs.google.com/document/d/abc/edit", words: 84))
    #expect(!GoogleDocs.hidesText(url: "https://docs.google.com/document/d/abc/edit", words: 900))
    #expect(!GoogleDocs.hidesText(url: "https://example.com/doc", words: 10))
}

@Test func captureFocusReturningDoesNotRestoreRevokedAdmission() {
    let permit = EffectPermit(expiresAt: ProcessInfo.processInfo.systemUptime + 60)
    #expect(permit.valid)
    CaptureObservation.observedChange(permit)
    #expect(!permit.valid)
    CaptureObservation.observedChange(permit)
    #expect(!permit.valid)
}

@MainActor @Test func captureLimitsProduceAnActionablePartialResult() {
    var walker = ScreenReader.Walker(deadline: Date().addingTimeInterval(-1))
    walker.walk(AXUIElementCreateApplication(getpid()))
    #expect(walker.partial && walker.blocks.isEmpty)
    let capture = ScreenText.Capture(title: "Fixture", url: "https://notes.example/a", blocks: [.line("Some words")], partial: true)
    #expect(capture.note(url: capture.url!).markdown.contains("Partial capture"))
    let result = Application.captureStatus(words: 2, from: "Fixture", copied: true, copyProblem: nil, kept: capture.text,
                                   whole: capture.text, thin: false, leftBehind: nil, partial: true)
    if case let .failed(message) = result { #expect(message.contains("Partial capture") && message.contains("Copied")) }
    else { Issue.record("Partial capture warning missing") }
}

@Test func pinnedClipAddressIsNotTheWindowChangeFingerprint() {
    for page in ["https://docs.google.com/document/d/synthetic-example/edit",
                 "https://www.youtube.com/watch?v=abcdefghijk", "https://example.org/notes"] {
        for document in [page, "https://example.org/stale"] {
            let fingerprint = page + " | " + document
            #expect(ScreenText.Origin.clipAddress(page: page, document: fingerprint) == page)
        }
        #expect(ScreenText.Origin.clipAddress(page: nil, document: page) == page)
    }
    #expect(ScreenText.Origin.clipAddress(page: nil, document: nil) == nil)
}

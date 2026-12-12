import AppKit
import Testing
@testable import CursusVox

@MainActor @Suite(.serialized) struct SettingsPresentationTests {
    private func fields<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var matches: [T] = []
        if let match = view as? T { matches.append(match) }
        return matches + view.subviews.flatMap { fields(type, in: $0) }
    }

    @Test func settingsCategoriesStayAvailableAndControlsTrackTheSelectedRoute() throws {
        _ = NSApplication.shared
        let home = HomePanel()
        home.select(.settings)
        let root = try #require(home.popover.contentViewController?.view)
        let sections = try #require(fields(NSPopUpButton.self, in: root).first {
            $0.accessibilityLabel() == "Settings category"
        })
        #expect(sections.enclosingScrollView == nil)
        #expect(sections.itemTitles == ["Dictation", "Capture", "General"])
        #expect(sections.accessibilityHelp()?.contains("Capture") == true)
        #expect(home.engine.enclosingScrollView != nil)
        let original = home.speechModel.selectedItem?.representedObject as? String
        for index in [4, 2, 1, 3, 0] {
            home.engine.selectItem(at: index)
            home.refreshPrices()
            #expect(home.speechModel.isHiddenOrHasHiddenAncestor == (index != 0))
            #expect(home.scribeModel.isHiddenOrHasHiddenAncestor == (index != 4))
        }
        #expect(home.speechModel.selectedItem?.representedObject as? String == original)
        home.showDictationKey(fn: false)
        let labels = fields(NSTextField.self, in: root).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        #expect(labels.contains("⌃") && labels.contains("⌥") && labels.contains("space"))
        home.showDictationKey(fn: true)
        let fnLabels = fields(NSTextField.self, in: root).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        #expect(fnLabels.contains("fn") && !fnLabels.contains("⌃") && fnLabels.contains("space"))
        home.engine.selectItem(at: 4)
        home.refreshPrices()
        let note = try #require(fields(NSTextField.self, in: root).first {
            !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains("ElevenLabs")
        })
        for word in ["audio", "dictionary", "credits", "retention", "OpenRouter"] {
            #expect(note.stringValue.localizedCaseInsensitiveContains(word))
        }
        home.setStatus("On-device fallback", ok: false, cloudUnavailable: true)
        let warning = try #require(fields(NSTextField.self, in: root).first {
            $0.stringValue == "Scribe key unavailable"
        })
        #expect(!warning.isHiddenOrHasHiddenAncestor)
        home.setStatus("Ready", ok: true)
        #expect(warning.stringValue == "Voice input")
        let buttons = fields(NSButton.self, in: root)
        var keys = 0, languages = 0
        home.manageCredentials = { keys += 1 }
        home.chooseLanguages = { languages += 1 }
        try #require(buttons.first { $0.title == "Provider keys…" }).performClick(nil)
        try #require(buttons.first { $0.title == "Speech languages…" }).performClick(nil)
        #expect(keys == 1 && languages == 1)
    }

    @Test func categoryMenuDefersCatalogueUntilSelectionCompletes() async throws {
        _ = NSApplication.shared
        let home = HomePanel()
        home.select(.settings)
        let root = try #require(home.popover.contentViewController?.view)
        let category = try #require(fields(NSPopUpButton.self, in: root).first {
            $0.accessibilityLabel() == "Settings category"
        })
        let menu = try #require(category.menu)
        let center = NotificationCenter.default
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        #expect(home.modelMenuTracking)
        var commits = 0
        let id = "fixture/new-speech-model"
        home.updateCatalogue(cleanup: home.cleanupModels, speech: home.speechModelIDs + [id]) { commits += 1 }
        #expect(commits == 0)
        #expect(!home.speechModelIDs.contains(id))
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        #expect(!home.modelMenuTracking)
        #expect(commits == 0)
        category.selectItem(at: 1)
        _ = category.sendAction(category.action, to: category.target)
        // Drain the queued catalogue update after AppKit delivers the selection.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(commits == 1)
        #expect(home.speechModelIDs.contains(id))
        #expect(category.indexOfSelectedItem == 1)
        #expect(!home.screenText.isHiddenOrHasHiddenAncestor)
    }

    @Test func longModelNamesPreserveFocusAndFitThePanel() throws {
        _ = NSApplication.shared
        let home = HomePanel()
        let host = NSWindow(contentRect: NSRect(origin: .zero, size: HomePanel.size),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        defer { host.contentView = nil }
        home.showDictationKey(fn: false)
        home.select(.settings)
        let root = try #require(home.popover.contentViewController?.view)
        host.contentView = root
        let id = "fixture/" + String(repeating: "multilingual-transcription-", count: 6)
        home.engine.selectItem(at: 0)
        home.aiCleanup.state = .on
        home.speechModelIDs = [id]
        home.speechModel.selectItem(at: 0)
        home.refreshPrices()
        root.layoutSubtreeIfNeeded()
        let keys = fields(NSTextField.self, in: root).filter { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "space" }
        let lastCap = try #require(keys.first?.superview)
        let keyEdge = lastCap.convert(lastCap.bounds, to: root).maxX
        #expect(keyEdge > HomePanel.size.width - 40 && keyEdge < HomePanel.size.width)
        try #require(host.makeFirstResponder(home.customModelField))
        let editor = try #require(home.customModelField.currentEditor())
        home.updateCatalogue(cleanup: home.cleanupModels, speech: ["fixture/other", id])
        root.layoutSubtreeIfNeeded()
        #expect(host.firstResponder === editor)
        #expect(home.speechModel.selectedItem?.representedObject as? String == id)
        #expect(home.speechModel.selectedItem?.toolTip == id)
        let frame = home.speechModel.convert(home.speechModel.bounds, to: root)
        #expect(root.bounds.width == HomePanel.size.width)
        #expect(frame.width > 100 && frame.minX > 0 && frame.maxX < HomePanel.size.width)
    }

    // Only the real Settings view in an offscreen window, with synthetic selections.
    @Test func renderSettingsSelectionForReview() async throws {
        guard let dir = ProcessInfo.processInfo.environment["CURSUS_RENDER_SETTINGS"] else { return }
        let app = NSApplication.shared
        await KoaFrames.shared.load(from: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Koa"))
        let previous = app.appearance
        defer { app.appearance = previous }
        for (theme, name) in [(NSAppearance.Name.darkAqua, "Dark"), (.aqua, "Light")] {
            app.appearance = NSAppearance(named: theme)
            let home = HomePanel()
            app.effectiveAppearance.performAsCurrentDrawingAppearance { home.showDictationKey(fn: true) }
            home.engine.selectItem(at: 4)
            home.aiCleanup.state = .off
            home.livePreview.state = .on
            home.todaysCosts = { ("≈ $0.012 USD · 340 words today · 1,240 all-time", nil) }
            home.select(.settings)
            let host = NSWindow(contentRect: NSRect(origin: .zero, size: HomePanel.size),
                                styleMask: [.borderless], backing: .buffered, defer: false)
            defer { host.contentView = nil }
            let root = try #require(home.popover.contentViewController?.view)
            host.contentView = root
            let sections = try #require(fields(NSPopUpButton.self, in: root).first {
                $0.accessibilityLabel() == "Settings category"
            })
            for (section, engine, suffix) in [(0, 4, "Scribe"), (0, 2, "Local"), (0, 0, "Cloud"),
                                               (1, 4, "Capture"), (2, 4, "General")] {
                home.engine.selectItem(at: engine)
                home.setStatus(engine == 4 ? "On-device fallback" : engine == 0 ? "Key available" : "Ready",
                               ok: engine != 4, cloudUnavailable: engine == 4)
                home.refreshPrices()
                sections.selectItem(at: section)
                _ = sections.sendAction(sections.action, to: sections.target)
                root.layoutSubtreeIfNeeded()
                await Task.yield()
                root.layoutSubtreeIfNeeded()
                root.displayIfNeeded()
                #expect(root.bounds.size == HomePanel.size)
                if section == 0 {
                    for control in [home.engine, home.shortcut, home.aiCleanup, home.livePreview] as [NSControl] {
                        let frame = control.convert(control.bounds, to: root)
                        #expect(frame.width > 0 && frame.minX > 0 && frame.maxX < HomePanel.size.width)
                    }
                }
                CATransaction.flush()
                let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(root.bounds.width * 2),
                    pixelsHigh: Int(root.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = root.bounds.size
                root.cacheDisplay(in: root.bounds, to: rep)
                let file = URL(fileURLWithPath: dir).appendingPathComponent(name + "-" + suffix + ".png")
                try #require(rep.representation(using: .png, properties: [:])).write(to: file)
            }
        }
    }
}

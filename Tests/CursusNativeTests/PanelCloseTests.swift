import AppKit
import Testing
@testable import CursusVox

// Settings › Panel: on (the default), the panel closes on any click elsewhere; off, it stays.
@MainActor @Test func panelClosesOnOutsideClicksUnlessPinned() {
    let home = HomePanel()
    home.closesOnOutsideClick.state = .on
    home.applyCloseBehavior()
    #expect(home.popover.behavior == .applicationDefined)
    home.closesOnOutsideClick.state = .off
    home.applyCloseBehavior()
    #expect(home.popover.behavior == .applicationDefined)
    #expect(!home.watchingOutsideClicks)   // nothing is watched while the panel is closed
}

// Flipping the switch while the panel is open adds or removes the monitor at once (on, off, on).
@MainActor @Test func outsideClickMonitorFollowsTheSwitchWhileOpen() {
    let home = HomePanel()
    home.closesOnOutsideClick.state = .on
    home.syncOutsideClicks(shown: true)
    #expect(home.watchingOutsideClicks)
    home.closesOnOutsideClick.state = .off
    home.syncOutsideClicks(shown: true)
    #expect(!home.watchingOutsideClicks)
    home.closesOnOutsideClick.state = .on
    home.syncOutsideClicks(shown: true)
    #expect(home.watchingOutsideClicks)
    home.syncOutsideClicks(shown: false)   // closed: nothing watched
    #expect(!home.watchingOutsideClicks)
}


@MainActor @Test func catalogueRefreshDoesNotRebuildTrackingModelMenu() async throws {
    let home = HomePanel()
    let menu = try #require(home.speechModel.menu)
    let selected = try #require(home.speechModel.selectedItem?.representedObject as? String)
    let before = home.speechModel.itemArray.map { $0.representedObject as? String }
    home.beginMenuTracking(menu)
    home.updateCatalogue(cleanup: home.cleanupModels, speech: home.speechModelIDs + ["synthetic/fixture-one"])
    home.updateCatalogue(cleanup: home.cleanupModels, speech: home.speechModelIDs + ["synthetic/fixture-two"])
    home.refreshPrices()
    #expect(home.modelMenuTracking)
    #expect(home.speechModel.itemArray.map { $0.representedObject as? String } == before)
    home.endMenuTracking(menu)
    home.updateCatalogue(cleanup: home.cleanupModels, speech: home.speechModelIDs + ["synthetic/fixture-three"])
    try await Task.sleep(for: .milliseconds(35))
    #expect(!home.modelMenuTracking)
    #expect(home.speechModel.selectedItem?.representedObject as? String == selected)
    #expect(home.speechModel.itemArray.contains { $0.representedObject as? String == "synthetic/fixture-three" })
    #expect(!home.speechModel.itemArray.contains { $0.representedObject as? String == "synthetic/fixture-two" })
    #expect(!home.speechModel.itemArray.contains { $0.representedObject as? String == "synthetic/fixture-one" })
}


@MainActor @Test func catalogueCommitWaitsForUserSelectionAndIgnoresUnownedMenus() async throws {
    let home = HomePanel()
    let unrelated = NSMenu(title: "Unrelated menu")
    home.beginMenuTracking(unrelated)
    #expect(!home.modelMenuTracking)
    let menu = try #require(home.cleanupModel.menu)
    let newID = "synthetic/new-cleanup-model"
    let new = AICleanup.Model(id: newID, providers: [], reasoning: nil, name: "Synthetic catalogue model")
    var committed = 0
    home.beginMenuTracking(menu)
    home.updateCatalogue(cleanup: home.cleanupModels + [new], speech: home.speechModelIDs, committed: {
        committed += 1
        if let i = home.cleanupModel.itemArray.firstIndex(where: { $0.representedObject as? String == newID }) {
            home.cleanupModel.selectItem(at: i)
        }
    })
    #expect(committed == 0)
    #expect(!home.cleanupModels.contains { $0.id == newID })
    home.endMenuTracking(menu)
    try await Task.sleep(for: .milliseconds(35))
    #expect(committed == 1)
    #expect(home.cleanupModel.selectedItem?.representedObject as? String == newID)
}

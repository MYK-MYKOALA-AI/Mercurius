import Foundation
import Testing
@testable import CursusVox

@Suite struct StudioCompositeDestinationPinTests {
    @Test func changedDirectoryCannotReceiveStaging() throws {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let chosenURL = tmp.appendingPathComponent("chosen", isDirectory: true)
        let moved = tmp.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: chosenURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tmp) }
        let chosen = try #require(StudioRecordingDestination.ChosenFolder(chosenURL))
        let pinned = try #require(chosen.reattest())
        try FileManager.default.moveItem(at: chosenURL, to: moved)
        try FileManager.default.createDirectory(at: chosenURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(chosen.reattest() == nil)
        #expect(throws: StudioStaging.Failure.changed) {
            _ = try StudioStaging(destination: chosenURL.appendingPathComponent("saved.mp4"), id: UUID(), expectedParent: pinned)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: chosenURL.path).isEmpty)
    }
}

import Darwin
import Foundation
import XCTest
@testable import CursusVox

final class StudioRecordingDestinationTests: XCTestCase {
    private let fm = FileManager.default
    private func fakeHome(_ body: (URL, URL, URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("studio-destination-" + UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        let movies = base.appendingPathComponent("Movies"), desktop = base.appendingPathComponent("Desktop")
        try fm.createDirectory(at: desktop, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try body(base, movies, desktop)
    }

    func testCreatesOnlyPrivateStorageAndExactShortcutAndReusesIt() throws {
        try fakeHome { home, movies, desktop in
            guard case .ready(let first) = StudioRecordingDestination.prepareForUserAction(homeURL: home) else {
                return XCTFail("First setup refused")
            }
            let folder = movies.appendingPathComponent("Mercurius Recordings")
            XCTAssertEqual(first.folderURL.path, folder.path)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: first.shortcutURL.path), "../Movies/Mercurius Recordings")
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
            let attrs = try fm.attributesOfItem(atPath: folder.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
            guard case .ready(let second) = StudioRecordingDestination.prepareForUserAction(homeURL: home) else {
                return XCTFail("Existing correct link not recognized")
            }
            XCTAssertEqual(first.reattestedStorage()?.identity, second.reattestedStorage()?.identity)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: desktop.path), ["Mercurius Recordings"])
        }
    }
    func testUnrelatedDesktopItemsPreservedAndFallbackMandatory() throws {
        for kind in ["file", "directory", "link"] {
            try fakeHome { home, _, desktop in
                let item = desktop.appendingPathComponent("Mercurius Recordings")
                switch kind {
                case "file": try Data("keep".utf8).write(to: item)
                case "directory": try fm.createDirectory(at: item, withIntermediateDirectories: false)
                default: try fm.createSymbolicLink(atPath: item.path, withDestinationPath: "/does/not/exist")
                }
                guard case .chooseDestination(.shortcutConflict) = StudioRecordingDestination.prepareForUserAction(homeURL: home) else {
                    return XCTFail("Conflicting item must never be reused")
                }
                switch kind {
                case "file": XCTAssertEqual(try Data(contentsOf: item), Data("keep".utf8))
                case "directory": XCTAssertEqual(try fm.contentsOfDirectory(atPath: item.path), [])
                default: XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: item.path), "/does/not/exist")
                }
            }
        }
    }
    func testSymlinkMovieParentAndStorageRefusedWithoutWritesThroughLink() throws {
        for nested in [false, true] {
            try fakeHome { home, movies, desktop in
                if nested { try fm.createDirectory(at: movies, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                let link = nested ? movies.appendingPathComponent("Mercurius Recordings") : movies
                try fm.createSymbolicLink(atPath: link.path, withDestinationPath: desktop.path)
                guard case .chooseDestination(.unavailableStorage) = StudioRecordingDestination.prepareForUserAction(homeURL: home) else {
                    return XCTFail("Unexpected symlink traversal")
                }
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: desktop.path), [])
            }
        }
    }
    func testPreexistingSharedStorageNotChmoddedAndNoDesktopCreated() throws {
        try fakeHome { home, movies, desktop in
            let folder = movies.appendingPathComponent("Mercurius Recordings")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            XCTAssertEqual(chmod(folder.path, 0o755), 0)
            guard case .chooseDestination(.unavailableStorage) = StudioRecordingDestination.prepareForUserAction(homeURL: home) else {
                return XCTFail("Shared folder must not become recording storage")
            }
            XCTAssertEqual((try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue, 0o755)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: desktop.path), [])
        }
    }
    func testMissingDesktopIsNotCreatedAndReplacementInvalidatesHeldFolder() throws {
        try fakeHome { home, movies, desktop in
            try fm.removeItem(at: desktop)
            guard case .chooseDestination(.unavailableDesktop) = StudioRecordingDestination.prepareForUserAction(homeURL: home) else {
                return XCTFail("An unavailable Desktop requires a real user choice")
            }
            XCTAssertFalse(fm.fileExists(atPath: desktop.path))
            try fm.createDirectory(at: desktop, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            guard case .ready(let a) = StudioRecordingDestination.prepareForUserAction(homeURL: home) else { return XCTFail() }
            try fm.moveItem(at: a.folderURL, to: movies.appendingPathComponent("preserved-original"))
            try fm.createDirectory(at: a.folderURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            XCTAssertNil(a.reattestedStorage())
        }
    }
}

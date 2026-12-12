import Darwin
import Foundation

/// Explicit first-recording setup only. No work during initialization or application launch.
/// The Desktop item is a convenience link; publishers only use the separately held Movies folder.
enum StudioRecordingDestination {
    static let name = "Mercurius Recordings"
    private static let relativeTarget = "../Movies/" + name
    enum Problem: Equatable { case unavailableStorage, unavailableDesktop, shortcutConflict, folderChanged }
    enum Result { case ready(Location), chooseDestination(Problem) }

    struct Location {
        let folderURL: URL
        let shortcutURL: URL
        fileprivate let homeURL: URL
        fileprivate let home: SafeFolder
        fileprivate let movies: SafeFolder
        fileprivate let storage: SafeFolder
        fileprivate let desktop: SafeFolder

        /// Call again at publication. A URL or a Desktop shortcut alone never authorizes writing.
        func reattestedStorage() -> SafeFolder? {
            guard let now = try? openHome(homeURL), same(now, home),
                  let m = try? now.folder("Movies", create: false), same(m, movies), owned(m),
                  let s = try? m.folder(name, create: false), same(s, storage), owned(s, privateOnly: true),
                  let d = try? now.folder("Desktop", create: false), same(d, desktop), owned(d),
                  correctLink(in: d, absolute: folderURL.path) else { return nil }
            return storage
        }
    }

    /// A folder deliberately chosen in the system Open panel. It must be local,
    /// owned by this user and still the same directory at the start of a run.
    struct ChosenFolder {
        let url: URL
        private let pinned: SafeFolder

        init?(_ url: URL) {
            guard url.isFileURL, (url.host ?? "").isEmpty,
                  let folder = try? SafeFolder.open(url, followLink: false, create: false),
                  owned(folder), folder.identity != nil else { return nil }
            self.url = url
            pinned = folder
        }

        func reattest() -> SafeFolder? {
            guard let current = try? SafeFolder.open(url, followLink: false, create: false),
                  owned(current), same(current, pinned) else { return nil }
            return pinned
        }
    }

    /// Invoke only in response to first recording/setup. An unavailable or existing
    /// unrelated shortcut routes to a user-selected destination; nothing is ever replaced.
    static func prepareForUserAction(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) -> Result {
        guard let h = try? openHome(homeURL),
              let m = try? h.folder("Movies", create: true), owned(m),
              let s = try? m.folder(name, create: true), owned(s, privateOnly: true) else {
            return .chooseDestination(.unavailableStorage)
        }
        guard let d = try? h.folder("Desktop", create: false), owned(d) else {
            return .chooseDestination(.unavailableDesktop)
        }
        let destination = homeURL.appendingPathComponent("Movies", isDirectory: true).appendingPathComponent(name)
        let shortcut = homeURL.appendingPathComponent("Desktop", isDirectory: true).appendingPathComponent(name)
        // Atomically create only when absent. Never unlink, replace, chmod or follow an existing item.
        if symlinkat(relativeTarget, d.fd, name) != 0 {
            guard errno == EEXIST else { return .chooseDestination(.unavailableDesktop) }
        }
        guard correctLink(in: d, absolute: destination.path) else { return .chooseDestination(.shortcutConflict) }
        let location = Location(folderURL: destination, shortcutURL: shortcut, homeURL: homeURL,
                                home: h, movies: m, storage: s, desktop: d)
        return location.reattestedStorage() != nil ? .ready(location) : .chooseDestination(.folderChanged)
    }

    private static func openHome(_ url: URL) throws -> SafeFolder {
        let path = url.path
        guard url.isFileURL, (url.host ?? "").isEmpty, path.hasPrefix("/"), path != "/" else {
            throw SafeFolder.Problem.rejected
        }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy(SafeFolder.plain) else { throw SafeFolder.Problem.rejected }
        let root = try SafeFolder.open(URL(fileURLWithPath: "/"), followLink: false, create: false)
        let home = try root.folder(parts, create: false)
        guard owned(home) else { throw SafeFolder.Problem.rejected }
        return home
    }

    private static func same(_ other: SafeFolder, _ pinned: SafeFolder) -> Bool {
        guard let id = pinned.identity else { return false }
        return other.identity == id
    }

    private static func owned(_ folder: SafeFolder, privateOnly: Bool = false) -> Bool {
        var st = stat(), fs = statfs()
        guard fstat(folder.fd, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == geteuid(),
              fstatfs(folder.fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        return privateOnly ? (st.st_mode & 0o7777 == 0o700) : (st.st_mode & 0o022 == 0)
    }

    private static func correctLink(in desktop: SafeFolder, absolute: String) -> Bool {
        var st = stat()
        guard fstatat(desktop.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFLNK,
              st.st_uid == geteuid() else { return false }
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let n = bytes.withUnsafeMutableBytes { readlinkat(desktop.fd, name, $0.baseAddress!.assumingMemoryBound(to: CChar.self), $0.count) }
        guard n > 0, n < bytes.count else { return false }
        let link = bytes.prefix(n)
        return link.elementsEqual(relativeTarget.utf8) || link.elementsEqual(absolute.utf8)
    }
}

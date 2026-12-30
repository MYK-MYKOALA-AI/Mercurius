import Foundation

// The Beta is a separate app: its own settings, permissions and files.
// Anything stored outside UserDefaults takes its name from here.
struct AppIdentity: Equatable, Sendable {
    static let stable = AppIdentity(id: "au.com.mykoala.mercurius", name: "Mercurius")
    static let beta = AppIdentity(id: "au.com.mykoala.mercurius.beta", name: "Mercurius Beta")
    static let current = resolve(bundleID: Bundle.main.bundleIdentifier)

    let id: String
    let name: String

    static func resolve(bundleID: String?) -> AppIdentity { bundleID == beta.id ? beta : stable }

    // Both apps listen for the same shortcut, so an unasked-for Beta must not start beside stable.
    var opensAtLoginByDefault: Bool { self == .stable }

    func supportFolder(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/\(name)", isDirectory: true)
    }
    func logFolder(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Logs/\(name)", isDirectory: true)
    }
}

import Foundation
import Testing
@testable import CursusVox

@Test func diskImageCopyMustMoveButAnInstalledOneStarts() {
    #expect(LaunchBlock.mustMove(path: "/Volumes/Mercurius/Mercurius.app", readOnly: true))
    #expect(LaunchBlock.mustMove(path: "/private/var/folders/x/AppTranslocation/y/d/Mercurius.app", readOnly: true))
    #expect(!LaunchBlock.mustMove(path: "/Applications/Mercurius.app", readOnly: true))
    #expect(!LaunchBlock.mustMove(path: "/Volumes/External/Mercurius.app", readOnly: false))
}

@Test func twoCopiesOpenedTogetherLeaveExactlyOneRunning() {
    let now = Date(timeIntervalSinceReferenceDate: 1_000)
    let pairs: [(LaunchBlock.Copy, LaunchBlock.Copy)] = [
        (.init(launched: now - 60, pid: 900), .init(launched: now, pid: 20)),
        (.init(launched: now, pid: 20), .init(launched: now, pid: 21)),
        (.init(launched: nil, pid: 20), .init(launched: nil, pid: 21)),
        (.init(launched: nil, pid: 900), .init(launched: now, pid: 20))
    ]
    for (first, second) in pairs {
        #expect(LaunchBlock.earlier([second], than: first).isEmpty)
        #expect(LaunchBlock.earlier([first], than: second) == [first.pid])
    }
}

@Test func anAppWithoutAProcessIsNotAnotherCopy() {
    let me = LaunchBlock.Copy(launched: .now, pid: 20)
    #expect(LaunchBlock.earlier([.init(launched: nil, pid: -1), .init(launched: nil, pid: 0)], than: me).isEmpty)
}

@Test func aCopyThatIsQuittingDoesNotBlockItsReplacement() {
    var checks = 0
    #expect(!LaunchBlock.stays([7], alive: { _ in checks += 1; return checks < 10 }, wait: {}))
    #expect(checks == 10)
    #expect(LaunchBlock.stays([7], alive: { _ in true }, wait: {}))
    #expect(!LaunchBlock.stays([], alive: { _ in true }, wait: {}))
}

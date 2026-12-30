import Foundation
import Testing
@testable import CursusVox

@Test func betaSharesNoStorageWithStable() {
    let home = URL(fileURLWithPath: "/tmp/fixture-home")
    let stable = AppIdentity.resolve(bundleID: "au.com.mykoala.mercurius")
    let beta = AppIdentity.resolve(bundleID: "au.com.mykoala.mercurius.beta")
    #expect(beta == .beta && stable == .stable)
    #expect(AppIdentity.resolve(bundleID: nil) == .stable)
    // Released copies must keep finding the settings and logs they already have.
    #expect(stable.supportFolder(home: home).path == "/tmp/fixture-home/Library/Application Support/Mercurius")
    #expect(stable.logFolder(home: home).path == "/tmp/fixture-home/Library/Logs/Mercurius")
    #expect(beta.supportFolder(home: home) != stable.supportFolder(home: home))
    #expect(beta.logFolder(home: home) != stable.logFolder(home: home))
    #expect(stable.opensAtLoginByDefault && !beta.opensAtLoginByDefault)
    #expect(beta.id != stable.id && beta.name != stable.name)
}

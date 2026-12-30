import Foundation
import Testing
import os
@testable import CursusVox

private struct ReplyBytes: AsyncSequence, Sendable {
    let onMain = OSAllocatedUnfairLock(initialState: false)
    let count: Int
    func makeAsyncIterator() -> Iterator {
        onMain.withLock { $0 = Thread.isMainThread }
        return Iterator(remaining: count)
    }
    struct Iterator: AsyncIteratorProtocol {
        var remaining: Int
        mutating func next() async -> UInt8? {
            guard remaining > 0 else { return nil }
            remaining -= 1
            return 65
        }
    }
}

@MainActor @Test func providerReplyStartsDrainingOffMain() async throws {
    let bytes = ReplyBytes(count: 4096)
    let data = try await AICleanup.readReply(bytes, limit: 4096)
    let main = bytes.onMain.withLock { $0 }
    print("MEASURE reply iterator on main", main, "bytes", data.count)
    #expect(!main)
    #expect(data == Data(repeating: 65, count: 4096))
}

@MainActor @Test func replyCeilingRejectsOverflowButRefusalReadsOnlyAPrefix() async throws {
    await #expect(throws: AudioFailure.limit) {
        _ = try await AICleanup.readReply(ReplyBytes(count: 65), limit: 64)
    }
    let prefix = try await AICleanup.readReply(ReplyBytes(count: 65), limit: 64, prefixOnly: true)
    #expect(prefix.count == 64)
}

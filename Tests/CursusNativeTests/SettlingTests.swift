import Testing
@testable import CursusVox

private func finished(isPage: Bool, _ words: [Int]) -> Int? {
    var settling = ScreenText.Settling(isPage: isPage)
    return words.firstIndex { settling.isDone(words: $0) }
}

@Test func aPictureWithFewWordsIsReadWithoutWaiting() {
    #expect(finished(isPage: false, [3, 3, 3]) == 2)
    #expect(finished(isPage: false, [0, 0, 0]) == 2)
    #expect(finished(isPage: false, [3, 3, 30]) == 2)
    #expect(finished(isPage: false, [3, 9, 12]) == nil)
    #expect(finished(isPage: false, [40]) == 0)
}

@Test func aSlowPageGetsTimeToLoad() {
    #expect(finished(isPage: true, Array(repeating: 0, count: 20)) == nil)
    #expect(finished(isPage: true, [6, 6, 6, 6]) == nil)
    #expect(finished(isPage: true, [6, 6, 6, 6, 6]) == 4)
    #expect(finished(isPage: true, [6, 200]) == 1)
}

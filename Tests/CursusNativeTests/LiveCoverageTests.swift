import AVFoundation
import CursusCore
import Speech
import Testing
@testable import CursusVox

// Times are in 20 ms blocks. Speech is loud, pauses are nearly silent.
private struct Take {
    var coverage = LiveCoverage()
    var blocks: [Float]
    init(speech: [Range<Int>], length: Int) {
        blocks = (0..<length).map { block in speech.contains { $0.contains(block) } ? 2000 : 4 }
    }
    mutating func hear(_ words: String, _ range: Range<Int>, final: Bool = false) {
        func time(_ block: Int) -> CMTime { CMTime(value: Int64(block * Loudness.block), timescale: 16_000) }
        coverage.receive(words, range: CMTimeRange(start: time(range.lowerBound), end: time(range.upperBound)), final: final)
    }
    // Two phrases with a pause between them, as Apple reports them: the guess
    // spans the pause, then the same words come back with a shorter range.
    static func paused(speech: [Range<Int>] = [0..<100, 120..<200]) -> Take {
        var take = Take(speech: speech, length: 220)
        take.hear("Keep the date open.", 0..<120)
        take.hear("Keep the date open.", 0..<100, final: true)
        take.hear(" Call me at ten.", 100..<220)
        take.hear(" Call me at ten.", 120..<200, final: true)
        return take
    }
    var text: String? { coverage.text(Loudness(blocks: blocks), frames: blocks.count * Loudness.block) }
}

@Test func quietGapsBetweenRepeatedWordsNeedNoSecondPass() {
    #expect(Take.paused().text == "Keep the date open.  Call me at ten.")
}

@Test func soundInsideAGapKeepsTheSecondPass() {
    // A short word on its own, then one that runs on from the phrase before it.
    #expect(Take.paused(speech: [0..<100, 108..<111, 120..<200]).text == nil)
    #expect(Take.paused(speech: [0..<105, 120..<200]).text == nil)
    // A click, or the tail of a word that was heard, isn't another word.
    #expect(Take.paused(speech: [0..<100, 108..<110, 120..<200]).text != nil)
    #expect(Take.paused(speech: [0..<104, 120..<200]).text != nil)
    // Two tails with a moment between them can be one word.
    #expect(Take.paused(speech: [0..<104, 116..<200]).text == nil)
}

@Test func quietWordsInsideAGapKeepTheSecondPass() {
    var take = Take.paused()
    for block in 105..<115 { take.blocks[block] = 180 }
    #expect(take.text == nil)
}

@Test func unprovenWordsKeepTheSecondPass() {
    var revised = Take(speech: [0..<100], length: 120)
    revised.hear("Do not send it.", 0..<120)
    revised.hear("Send it.", 0..<100, final: true)
    #expect(revised.text == nil)

    var waiting = Take.paused()
    waiting.hear(" No", 200..<220)
    #expect(waiting.text == nil)

    var overlapping = Take.paused()
    overlapping.hear("again", 190..<220, final: true)
    #expect(overlapping.text == nil)

    var beyond = Take.paused()
    beyond.hear(" No.", 200..<230, final: true)
    #expect(beyond.text == nil)

    var unheard = Take(speech: [0..<100], length: 200)
    unheard.hear("Keep it.", 0..<100)
    unheard.hear("Keep it.", 0..<100, final: true)
    #expect(unheard.text == nil)

    #expect(Take(speech: [], length: 50).text == nil)
}

@Test func aShortWordAtEitherEndKeepsTheSecondPass() {
    // Nothing was heard beside these, so they can't be the tail of a heard word.
    for word in [0..<4, 117..<120] {
        var take = Take(speech: [20..<100, word], length: 120)
        take.hear("Send the wire", 0..<120)
        take.hear("Send the wire", 20..<100, final: true)
        #expect(take.text == nil)
    }
}

@Test func speechWithoutAPauseKeepsTheSecondPass() {
    var take = Take(speech: [0..<150], length: 150)
    for block in 105..<150 { take.blocks[block] = 1200 }
    take.hear("Send the contract", 0..<150)
    take.hear("Send the contract", 0..<105, final: true)
    #expect(take.text == nil)
}

@Test func aGuessThatLostWordsKeepsTheSecondPass() {
    for earlier in ["Do not send it.", "Send it now."] {
        var take = Take(speech: [20..<100], length: 120)
        take.hear(earlier, 0..<120)
        take.hear("Send it.", 0..<120)
        take.hear("Send it.", 20..<100, final: true)
        #expect(take.text == nil)
    }
    var grown = Take(speech: [20..<100], length: 120)
    grown.hear("Send", 0..<110)
    grown.hear("Send it.", 0..<120)
    grown.hear("Send it.", 20..<100, final: true)
    #expect(grown.text == "Send it.")
}

@Test func aFinalWithoutWordsKeepsTheSecondPass() {
    var take = Take(speech: [0..<15, 20..<90], length: 100)
    take.hear("", 0..<20)
    take.hear("", 0..<15, final: true)
    take.hear("Send the wire", 20..<100)
    take.hear("Send the wire", 20..<100, final: true)
    #expect(take.text == nil)
}

@Test func anEarlierPhraseCannotCoverForOneThatLostAWord() {
    var take = Take(speech: [0..<100, 140..<200], length: 200)
    take.hear("Send the file", 0..<140)
    take.hear("Send the file", 0..<100, final: true)
    take.hear("not now", 100..<200)
    take.hear("now", 100..<200)
    take.hear("now", 140..<200, final: true)
    #expect(take.text == nil)
}

@Test func backgroundNoiseNeverHidesQuietWords() {
    var fan = Take(speech: [0..<100], length: 140)
    for block in 100..<110 { fan.blocks[block] = 280 }
    for block in 110..<140 { fan.blocks[block] = 550 }
    fan.hear("Send the contract", 0..<140)
    fan.hear("Send the contract", 0..<100, final: true)
    #expect(fan.text == nil)

    var cough = Take.paused()
    for block in 0..<30 { cough.blocks[block] = 30_000 }
    for block in 106..<112 { cough.blocks[block] = 900 }
    #expect(cough.text == nil)
}

@Test func severalClicksInOneGapKeepTheSecondPass() {
    #expect(Take.paused(speech: [0..<100, 106..<107, 109..<110, 120..<200]).text != nil)
    #expect(Take.paused(speech: [0..<100, 106..<108, 110..<112, 120..<200]).text == nil)
}

@Test func aLongGapKeepsTheSecondPass() {
    var take = Take(speech: [0..<100], length: 151)
    take.hear("Keep it.", 0..<151)
    take.hear("Keep it.", 0..<100, final: true)
    #expect(take.text == nil)
}

@Test func loudnessIgnoresHowTheAudioWasDelivered() async throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
    let budget = AudioBudget()
    let stream = DictationStream()
    for (frames, value) in [(100, 300), (540, 300), (320, -700), (50, 90)] as [(Int, Int16)] {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames { buffer.int16ChannelData![0][index] = value }
        stream.append(buffer, try budget.reserve(frames * 2))
    }
    stream.finish()
    for await _ in stream {}
    #expect(stream.heard.frames == 1010)
    #expect(stream.heard.loudness.blocks.map { $0.rounded() } == [300, 300, 700, 90])
}

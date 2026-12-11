import AppKit
import Testing
@testable import CursusVox

@MainActor struct WaveformTests {
    @Test func levelsStayBetweenFloorAndFull() {
        #expect(Waveform.level(0) == 0.05)
        #expect(Waveform.level(-1) == 0.05)
        #expect(Waveform.level(4) == 1)
    }
    @Test func historyUsesNineteenColumnsAtBothWidthsAndKeepsTheNewestSample() {
        for width in [64.0, 76.0, 116.0] {
            let wave = Waveform(frame: NSRect(x: 0, y: 0, width: width, height: 22))
            for _ in 0..<30 { wave.push(0) }
            wave.push(1); wave.settle()
            #expect(wave.matrixHistory.count == 19)
            #expect(wave.matrixHistory.last == 1)
            #expect(wave.matrixHistory.first == 0.05)
            wave.reset()
            #expect(wave.matrixHistory.isEmpty)
        }
    }
    @Test func matrixHasFixedDimensionsAndQuietInputIsDim() {
        let silence = Waveform.matrixCells(history: Array(repeating: 0.05, count: 19), thinking: false, time: 0, reduced: false)
        #expect(silence.count == 19 && silence.allSatisfy { $0.count == 7 })
        #expect(silence.flatMap { $0 }.allSatisfy { abs($0 - 0.11) < 0.0001 })
        let speech = Waveform.matrixCells(history: [0.9], thinking: false, time: 0, reduced: false)
        #expect(speech.last?.contains(where: { $0 > 0.5 }) == true)
        #expect(speech.first?.allSatisfy { $0 == 0.11 } == true)
    }
    @Test func matrixProcessingMovesButReducedMotionFreezesIt() {
        let first = Waveform.matrixCells(history: [], thinking: true, time: 0, reduced: false)
        let second = Waveform.matrixCells(history: [], thinking: true, time: 1, reduced: false)
        #expect(first != second)
        #expect(first.flatMap { $0 }.allSatisfy { $0 >= 0 && $0 <= 1 })
        let still = Waveform.matrixCells(history: [1], thinking: false, time: 0, reduced: true)
        #expect(still == Waveform.matrixCells(history: [], thinking: true, time: 8, reduced: true))
    }

}

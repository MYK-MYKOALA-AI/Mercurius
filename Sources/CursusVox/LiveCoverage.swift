import AVFoundation

// RMS of each 20 ms of audio the recogniser has read.
struct Loudness {
    static let block = 320
    private var complete: [Float] = []
    private var sum = 0.0
    private var count = 0
    init(blocks: [Float] = []) { complete = blocks }
    var blocks: [Float] { count == 0 ? complete : complete + [Float((sum / Double(count)).squareRoot())] }

    mutating func add(_ samples: UnsafeBufferPointer<Int16>) {
        for sample in samples {
            sum += Double(sample) * Double(sample)
            count += 1
            if count == Self.block {
                complete.append(Float((sum / Double(count)).squareRoot()))
                sum = 0; count = 0
            }
        }
    }
}

// Apple often finalises a phrase with a shorter range than its last guess, which
// leaves small gaps that no final result covers. The whole recording is then
// transcribed again on release. This proves when that second pass has nothing to
// find: every gap lay inside a guess that only ever grew and came back unchanged,
// and holds no sound of its own. Anything less keeps the second pass.
struct LiveCoverage {
    private static let longestGap = 16_000
    // In blocks. A shorter burst is a click. Sound that runs on from a heard
    // word may be its tail, but a short word such as "no" lasts longer.
    private static let burst = 2
    private static let tail = 4
    // Speech with no pause leaves no background level to compare a gap with.
    private static let clearestFloor: Float = 0.15

    private var guess: (range: Range<Int>, words: String, onlyGrew: Bool)?
    private var repeated: [Range<Int>] = []
    private var gaps: [Range<Int>] = []
    private var end = 0
    private var words = ""
    private var ordered = true

    mutating func receive(_ text: String, range: CMTimeRange, final: Bool) {
        guard ordered, range.isValid, range.start.isNumeric, range.end.isNumeric else { ordered = false; return }
        let start = Int((range.start.seconds * 16_000).rounded())
        let stop = Int((range.end.seconds * 16_000).rounded())
        guard start >= 0, stop > start else { ordered = false; return }
        guard final else {
            let grew = guess.map { old in
                old.onlyGrew && start == old.range.lowerBound && stop >= old.range.upperBound
                    && text.utf8.starts(with: old.words.utf8)
            }
            guess = (start..<stop, text, grew ?? true)
            return
        }
        guard start >= end else { ordered = false; return }
        if let guess, guess.onlyGrew, guess.range.overlaps(start..<stop), guess.words.utf8.elementsEqual(text.utf8) {
            repeated.append(guess.range)
        }
        if start > end { gaps.append(end..<start) }
        words += (words.isEmpty || text.isEmpty ? "" : " ") + text
        end = stop
        guess = nil
    }

    func text(_ loudness: Loudness, frames: Int) -> String? {
        guard ordered, guess == nil, end <= frames,
              !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let blocks = loudness.blocks
        let sorted = blocks.sorted()
        guard let last = sorted.indices.last else { return nil }
        let speech = sorted[last * 9 / 10], floor = sorted[last / 20]
        guard floor < speech * Self.clearestFloor else { return nil }
        // Steady background noise must not count as sound in a gap.
        let threshold = max(speech * 0.05, floor * 2)
        let quiet = (gaps + (end < frames ? [end..<frames] : [])).allSatisfy { gap in
            gap.count <= Self.longestGap
                && repeated.contains { $0.lowerBound <= gap.lowerBound && $0.upperBound >= gap.upperBound }
                && Self.isQuiet(blocks, gap, threshold, before: gap.lowerBound > 0, after: gap.upperBound < frames)
        }
        return quiet ? words : nil
    }

    // `before` and `after` say whether a heard word touches that side of the gap.
    private static func isQuiet(_ blocks: [Float], _ gap: Range<Int>, _ threshold: Float,
                                before: Bool, after: Bool) -> Bool {
        let first = gap.lowerBound / Loudness.block
        let limit = (gap.upperBound + Loudness.block - 1) / Loudness.block
        guard limit <= blocks.count else { return false }
        var start = first
        var loud = 0
        while start < limit {
            guard blocks[start] > threshold else { start += 1; continue }
            var stop = start
            while stop < limit, blocks[stop] > threshold { stop += 1 }
            let edge = before && start == first || after && stop == limit
            loud += stop - start
            if stop - start > (edge ? tail : burst) || loud > tail + burst { return false }
            start = stop
        }
        return true
    }
}

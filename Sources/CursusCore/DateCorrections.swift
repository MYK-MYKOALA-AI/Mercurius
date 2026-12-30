import Foundation

// One pass over original thoughts. A stop normally ends a thought, except
// immediately before a correction cue. Never feed a partial decision back in.
enum DateCorrections {
    struct DateEdit {
        let source: Range<String.Index>
        let target: String
        let ending: String
        var requestStart: String.Index?
    }

    struct Passage {
        let span: Range<String.Index>
        enum Action {
            case replace(DateEdit)
            case preserve
            case cancel(Range<String.Index>)
        }
        let action: Action
    }

    private struct Word {
        let spelling: Substring
        let key: String
        let mark: Substring
        var start: String.Index { spelling.startIndex }
        var end: String.Index { mark.endIndex }
        var mentionsDay: Bool {
            spelling.split(whereSeparator: { !$0.isLetter }).contains { TranscriptCleanup.weekdays.contains($0.lowercased()) }
        }
        var stop: Bool { mark.contains { ".!?".contains($0) } }
        var join: Bool { mark.isEmpty || mark == "," }
    }

    private static let cues = [["no", "i", "mean"], ["no", "wait"], ["i", "meant"]]
    private static let modifiers: Set<String> = ["next", "this"]
    private static let unsupported: Set<String> = [
        "last", "past", "previous", "prior", "following", "coming", "upcoming", "every", "each", "other",
        "first", "second", "third", "fourth", "fifth", "final", "alternate", "alternating", "weekly",
        "either", "or", "maybe", "probably", "possibly", "perhaps", "instead", "between", "excluding",
        "minus", "exclude", "skip", "around", "roughly", "week", "weeks",
        "morning", "afternoon", "evening", "night", "noon", "midnight"
    ]

    // Is this an attempted date, even if the grammar will reject it? Use
    // bounded lookahead so a weekday later in ordinary prose is not a target.
    private static func dateLead(_ word: Word) -> Bool {
        let key = word.key
        return word.mentionsDay || modifiers.contains(key) || unsupported.contains(key)
            || TranscriptCleanup.dates.contains(key) || TranscriptCleanup.isNegation(key)
            || TranscriptCleanup.restrictions.contains(key) || TranscriptCleanup.number(key)
            || ["on", "at", "for", "by", "to", "from"].contains(key)
    }

    private static func leadsToWeekday(_ words: [Word], from start: Int, until end: Int) -> Bool {
        for i in start..<min(start + 6, end) {
            if words[i].mentionsDay { return true }
            if words[i].stop || !dateLead(words[i]) { break }
        }
        return false
    }

    private static func attemptedDate(_ words: [Word], after cue: Range<Int>) -> Bool {
        let next = cue.upperBound
        guard next < words.count, !words[next].spelling.isEmpty else { return true }
        let lead = words[next]
        guard dateLead(lead) else { return false }
        // A determiner or preposition alone is weak evidence in a new sentence.
        // Wait for its object, preserving partial hypotheses in the meantime.
        if ["this", "next", "on", "for", "at", "by", "to", "from"].contains(lead.key) {
            return next + 1 == words.count || words[next + 1].key == "week"
                || TranscriptCleanup.number(words[next + 1].key)
                || leadsToWeekday(words, from: next, until: words.count)
        }
        return true
    }

    private static func dateEnding(_ words: [Word], in thought: Range<Int>) -> Bool {
        let last = words[thought.upperBound - 1]
        return last.mentionsDay || TranscriptCleanup.dates.contains(last.key) || TranscriptCleanup.number(last.key)
            || ["week", "am", "pm", "noon", "midnight", "morning", "afternoon", "evening", "night"].contains(last.key)
            || (thought.count > 1 && words[thought.upperBound - 2].key == "with")
    }

    private static func cueRange(_ words: [Word], at i: Int, enabled: Set<String>,
                                 continuing: Bool) -> (range: Range<Int>, valid: Bool)? {
        for cue in cues where words[i].key == cue[0] {
            let end = min(i + cue.count, words.count)
            let range = i..<end
            guard words[range].map(\.key).elementsEqual(cue.prefix(range.count)),
                  words[range].dropLast().allSatisfy(\.join) else { continue }
            let active = enabled.contains(cue.joined(separator: " "))
            guard active || continuing else { continue }
            if cue == ["i", "meant"], end < words.count, ["to", "at"].contains(words[end].key) { continue }
            // "No." is a reply. Unfinished "No" or "No, I" retracts the preview.
            if range.count < cue.count, !words[end - 1].join { continue }
            return (range, active && range.count == cue.count && words[end - 1].join)
        }
        return nil
    }

    private static func lineCommand(_ words: [Word], at i: Int) -> Bool {
        guard words[i].key == "new", words[i].mark.isEmpty, i + 1 < words.count else { return false }
        let previous = i == 0 || words[i - 1].stop ? nil : words[i - 1].key
        return TranscriptCleanup.breakCommand(previous: previous, unit: words[i + 1].key,
                                               following: i + 2 < words.count ? words[i + 2].key : nil)
    }

    // Speech sometimes joins a prose sentence to a scheduling question.
    // Keep the ordinary technical gate intact. Only reconsider a simple
    // first-person sentence followed by an explicit, complete question.
    private static func joinedQuestion(_ text: String) -> String.Index? {
        guard let dot = text.firstIndex(of: ".") else { return nil }
        let boundary = text.index(after: dot)
        let request = text[boundary...]
        guard request.hasPrefix("Can we ") || request.hasPrefix("Could we "),
              request.contains("?"), request.last.map({ ".!?".contains($0) }) == true,
              request.allSatisfy({ $0.isLetter || $0.isNumber || " ,.!?".contains($0) }),
              !TranscriptCleanup.isTechnical(String(request)) else { return nil }
        let opening = request.prefix(while: { $0 != "?" })
        guard !opening.contains(where: { ".!".contains($0) }) else { return nil }
        let question = opening.split(separator: " ")
        guard question.count >= 4, ["meet", "schedule", "book", "move", "reschedule"].contains(question[2]) else { return nil }
        let prefix = text[..<dot].split(separator: " ")
        guard prefix.count >= 4, let subject = prefix.first, ["I", "We"].contains(subject),
              let object = prefix.last, object.endIndex == dot, object.allSatisfy({ $0.isLowercase && $0.isLetter }),
              Vocabulary.ordinaryWords.contains(String(object)),
              !["file", "module", "type", "class", "code", "method", "identifier", "function", "path", "property",
                "variable", "folder", "command", "url", "link", "domain", "api", "key", "widget"].contains(object)
        else { return nil }
        let determiner = ["the", "this", "that", "our", "your", "my"].contains(prefix[prefix.count - 2])
        // A preference can take a four-word clause as its object. Require
        // the full construction, not just an -ing ending on a dotted token.
        let clause = prefix.count >= 6 && prefix[prefix.count - 4] == "what"
            && ["we", "you", "they"].contains(prefix[prefix.count - 3])
            && prefix[prefix.count - 2] == "are" && object.hasSuffix("ing")
        guard clause || determiner || ["this", "that", "it", "them"].contains(object) else { return nil }
        let objectLength = clause ? 4 : (determiner ? 2 : 1)
        let verb = prefix.count - objectLength - 1
        guard ["like", "liked", "love", "loved", "enjoy", "enjoyed", "appreciate", "appreciated"].contains(prefix[verb]),
              prefix[1..<verb].allSatisfy({ ["really", "very", "quite", "absolutely", "truly", "thoroughly"]
                  .contains($0.last == "," ? $0.dropLast() : $0) }) else { return nil }
        return boundary
    }

    static func scan(_ text: String, phrases: [String], language: String?, spokenBreaks: Bool) -> [Passage] {
        let enabled = Set(phrases.map { $0.lowercased() })
        guard cues.contains(where: { enabled.contains($0.joined(separator: " ")) }),
              text.localizedCaseInsensitiveContains("day") else { return [] }
        let technical = TranscriptCleanup.isTechnical(text, localRules: true)
        let boundary = technical ? joinedQuestion(text) : nil
        let words = text[(boundary ?? text.startIndex)...].split(whereSeparator: \.isWhitespace).map { token in
            var spelling = token
            while let c = spelling.last, ",.!?…".contains(c) { spelling.removeLast() }
            return Word(spelling: spelling, key: spelling.lowercased(), mark: token[spelling.endIndex...])
        }
        guard words.contains(where: \.mentionsDay) else { return [] }
        let english = language.map { $0.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first == "en" } ?? true
        var passages: [Passage] = []
        var front = text.startIndex
        var start = 0
        var contentStart = 0
        var attempts: [Range<Int>] = []
        let eligible = english && (!technical || boundary != nil)
        var valid = eligible
        var i = 0

        func finish() {
            let end = i
            defer {
                start = i
                contentStart = i
                attempts.removeAll(keepingCapacity: true)
                valid = eligible
            }
            guard let first = attempts.first, let last = attempts.last else { return }
            // A malformed first target must not hand a later weekday pair to
            // legacy cleanup. A valid edit still needs a weekday BEFORE cue one.
            let day = (start..<last.lowerBound).first { words[$0].mentionsDay }
            guard day != nil || leadsToWeekday(words, from: last.upperBound, until: end) else { return }
            if !technical, enabled.contains("scratch that"), words[end - 1].stop,
               end + 1 < words.count, words[end].key == "scratch", words[end].join,
               words[end + 1].key == "that", words[end + 1].stop || (end + 2 == words.count && words[end + 1].mark.isEmpty) {
                let original = words[start].start..<words[end - 1].end
                let lower = max(front, start > 0 ? words[start - 1].end : text.startIndex)
                let upper = lower == front && end + 2 < words.count ? words[end + 2].start : words[end + 1].end
                if lower == front { front = upper }
                passages.append(.init(span: lower..<upper, action: .cancel(original)))
                i = end + 2
                return
            }
            var edit: DateEdit?
            if valid, let day, day < first.lowerBound {
                edit = resolve(words, text: text, thought: contentStart..<end, day: day, attempts: attempts,
                               spokenBreaks: spokenBreaks)
            }
            let lower = edit?.source.lowerBound ?? words[start].start
            passages.append(.init(span: lower..<words[end - 1].end, action: edit.map(Passage.Action.replace) ?? .preserve))
        }

        while i < words.count {
            let cue = cueRange(words, at: i, enabled: enabled, continuing: !attempts.isEmpty)
            let stopped = i > start && words[i - 1].stop
            if let cue {
                let next = cue.range.upperBound
                let attempted = attemptedDate(words, after: cue.range)
                if stopped && (!attempted || (attempts.isEmpty && !dateEnding(words, in: start..<i))) {
                    finish()
                    continue
                }
                if i == start && !attempted {
                    // An introductory "No, wait, let's ..." is not a date cue.
                    // Keep it in the output, outside any later date repair.
                    contentStart = next
                } else {
                    valid = valid && cue.valid
                    attempts.append(cue.range)
                }
                i = next
            } else if stopped || (spokenBreaks && i > start && lineCommand(words, at: i)) {
                finish()
            } else {
                i += 1
            }
        }
        finish()
        if technical, !passages.isEmpty {
            if let boundary, passages.count == 1, passages[0].span.upperBound == text.endIndex,
               case var .replace(date) = passages[0].action,
               text[boundary...].firstIndex(of: "?") == date.source.upperBound, date.ending.hasSuffix("?") {
                date.requestStart = boundary
                return [Passage(span: passages[0].span, action: .replace(date))]
            }
            return [Passage(span: text.startIndex..<text.endIndex, action: .preserve)]
        }
        return passages
    }

    private struct Expression {
        let range: Range<Int>
        let value: String
        var qualified: Bool { range.count > 1 }
    }

    // Accept exactly one maximal date, never a valid tail of a longer expression.
    private static func expression(_ words: [Word], from start: Int, until end: Int) -> Expression? {
        guard start < end else { return nil }
        var i = start
        var modifier: String?
        var week = false
        if modifiers.contains(words[i].key) {
            modifier = words[i].key
            i += 1
            if i < end, words[i].key == "week" {
                week = true
                i += 1
                if i + 1 < end, words[i].key == modifier, words[i + 1].key == "week" { i += 2 }
            }
        }
        guard i < end, TranscriptCleanup.weekdays.contains(words[i].key) else { return nil }
        let day = String(words[i].spelling)
        i += 1
        if modifier == nil, i + 1 < end, modifiers.contains(words[i].key), words[i + 1].key == "week" {
            modifier = words[i].key
            week = true
            i += 2
            if i + 1 < end, words[i].key == modifier, words[i + 1].key == "week" { i += 2 }
        }
        guard words[start..<(i - 1)].allSatisfy(\.join) else { return nil }
        let value = modifier.map { week ? day + " " + $0 + " week" : $0 + " " + day } ?? day
        return Expression(range: start..<i, value: value)
    }

    private static func resolve(_ words: [Word], text: String, thought: Range<Int>, day: Int,
                                attempts: [Range<Int>], spokenBreaks: Bool) -> DateEdit? {
        var begin = day
        while begin > thought.lowerBound, day - begin < 4,
              modifiers.contains(words[begin - 1].key) || words[begin - 1].key == "week" { begin -= 1 }
        for word in words[thought.lowerBound..<begin] {
            let key = word.key
            guard word.join, !TranscriptCleanup.isNegation(key), !TranscriptCleanup.restrictions.contains(key),
                  !TranscriptCleanup.number(key), !TranscriptCleanup.dates.contains(key),
                  !unsupported.contains(key), !modifiers.contains(key),
                  key.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" }) else { return nil }
        }
        guard let initial = expression(words, from: begin, until: attempts[0].lowerBound) else { return nil }
        var current = initial
        var qualified = initial.qualified
        var question = false
        for cue in attempts {
            guard current.range.upperBound == cue.lowerBound else { return nil }
            let boundary = words[cue.lowerBound - 1]
            guard boundary.join || [".", "?", "!"].contains(boundary.mark) else { return nil }
            question = question || boundary.mark == "?"
            guard let next = expression(words, from: cue.upperBound, until: thought.upperBound) else { return nil }
            current = next
            qualified = qualified || current.qualified
        }
        // Terminals keep line commands literal. Preserve the established
        // bare weekday swap before a literal command, but never split a chain
        // there or move its question mark beyond the corrected date.
        let end = thought.upperBound
        if !spokenBreaks, !qualified, !question, current.range.upperBound < end,
           lineCommand(words, at: current.range.upperBound),
           !words[(current.range.upperBound + 2)..<end].contains(where: dateLead) {
            let source = words[begin].start..<words[initial.range.upperBound - 1].spelling.endIndex
            let tail = words[current.range.upperBound - 1].spelling.endIndex..<words[end - 1].end
            return DateEdit(source: source, target: current.value, ending: String(text[tail]))
        }
        guard (!qualified || current.qualified),
              validSuffix(words, from: current.range.upperBound, until: end) else { return nil }
        let last = words[end - 1]
        guard ["", ".", "?", "!"].contains(last.mark) else { return nil }
        let suffix = text[words[current.range.upperBound - 1].spelling.endIndex..<last.spelling.endIndex]
        return DateEdit(source: words[begin].start..<words[initial.range.upperBound - 1].spelling.endIndex,
                        target: current.value, ending: String(suffix) + (question ? "?" : String(last.mark)))
    }

    private static func validSuffix(_ words: [Word], from start: Int, until end: Int) -> Bool {
        guard start < end else { return true }
        guard end - start <= 5, words[(start - 1)..<(end - 1)].allSatisfy({ $0.mark.isEmpty }) else { return false }
        var i = start
        if words[i].key == "at" {
            guard i + 1 < end else { return false }
            let clock = words[i + 1].key
            i += 2
            if clock.wholeMatch(of: /([1-9]|1[0-2])/) != nil {
                guard i < end, ["am", "pm"].contains(words[i].key) else { return false }
                i += 1
            } else if clock.wholeMatch(of: /([1-9]|1[0-2])[ap]m/) == nil { return false }
        }
        if i == end { return true }
        guard i + 2 == end, words[i].key == "with" else { return false }
        let name = words[i + 1]
        return name.spelling.first?.isUppercase == true && name.spelling.allSatisfy(\.isLetter)
            && !TranscriptCleanup.functionWords.contains(name.key)
            && !["them", "him", "her", "me", "us", "someone", "anyone", "everyone", "whom", "who"].contains(name.key)
            && !TranscriptCleanup.dates.contains(name.key) && !TranscriptCleanup.isNegation(name.key)
            && !TranscriptCleanup.restrictions.contains(name.key) && !TranscriptCleanup.number(name.key)
            && !unsupported.contains(name.key) && !modifiers.contains(name.key)
    }
}

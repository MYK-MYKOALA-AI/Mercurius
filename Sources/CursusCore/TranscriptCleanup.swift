import Foundation

// Deterministic cleanup that runs on every transcript, online or not, plus the
// guard that decides whether an AI rewrite may replace it.
public enum TranscriptCleanup {
    // Only sounds that are never real words: "er" (ER), "mm" (5 mm) and "ah" stay.
    static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "erm", "hmm"]

    // Drops um/uh-style fillers, collapses marked stutters ("I want to, I want to",
    // "the, uh, the") and applies the user's replacements. It works on whole words:
    // a removed word takes its own punctuation and the space before it, and every
    // other character comes back exactly as spoken.
    public static func rules(_ text: String, vocabulary: Vocabulary, language: String? = nil,
                             spokenBreaks: Bool = true) -> String {
        result(text, vocabulary: vocabulary, language: language, spokenBreaks: spokenBreaks).text
    }

    public static func live(_ text: String, vocabulary: Vocabulary, language: String? = nil,
                            spokenBreaks: Bool = true) -> LiveTranscript {
        result(text, vocabulary: vocabulary, language: language, spokenBreaks: spokenBreaks)
    }

    public static func result(_ text: String, vocabulary: Vocabulary, language: String? = nil,
                              spokenBreaks: Bool = true) -> LiveTranscript {
        let edits = DateCorrections.scan(text, phrases: vocabulary.takeBacks, language: language, spokenBreaks: spokenBreaks)
        var changes: [LiveTranscript.Correction] = []
        var dictionary: [LiveTranscript.Correction] = []
        var output = ""
        // Only unprotected runs reach destructive cleanup. No sentinel characters
        // can be spoken, substituted by a dictionary entry or leaked on timeout.
        func appendOrdinary(_ part: Substring) {
            guard !part.isEmpty else { return }
            if !edits.isEmpty, part.allSatisfy(\.isWhitespace) { output += part; return }
            // The English cue may be in the protected span.
            let locale = language ?? (edits.isEmpty ? nil : "en")
            let edited = clean(String(part), vocabulary: vocabulary, language: locale,
                               spokenBreaks: spokenBreaks, changes: &changes)
            let revised = vocabulary.apply(edited)
            output += revised
            guard revised != edited else { return }
            for change in vocabulary.appliedCorrections(in: edited) {
                guard let arrow = change.range(of: " → ") else { continue }
                let target = String(change[arrow.upperBound...])
                if revised.contains(target) {
                    dictionary.append(.init(original: String(change[..<arrow.lowerBound]), replacement: target))
                }
            }
        }
        var cursor = text.startIndex
        var disposition = LiveTranscript.DateDisposition.none
        for edit in edits {
            if case let .replace(date) = edit.action, let boundary = date.requestStart {
                // Work in original indices. Only the output gains a space.
                output += text[cursor..<boundary]
                output += " "
                cursor = boundary
            }
            appendOrdinary(text[cursor..<edit.span.lowerBound])
            cursor = edit.span.upperBound
            if case let .cancel(original) = edit.action {
                if disposition == .none { disposition = .resolved }
                changes.append(.init(original: String(text[original]), replacement: ""))
                continue
            }
            guard case let .replace(date) = edit.action else {
                disposition = .preserved
                output += text[edit.span]
                continue
            }
            if disposition == .none { disposition = .resolved }
            let original = String(text[date.source])
            let offset = text.utf8.distance(from: text.startIndex, to: date.source.lowerBound)
            let start = output.utf8.count
            output += date.target
            let unique = edits.count == 1 && text.range(of: original, options: [.literal, .caseInsensitive]) == date.source
                && text.range(of: original, options: [.literal, .caseInsensitive, .backwards]) == date.source
            changes.append(.init(original: original, replacement: date.target,
                                 originalUTF8: offset..<(offset + original.utf8.count),
                                 replacementUTF8: start..<output.utf8.count, uniqueSource: unique))
            output += date.ending
        }
        appendOrdinary(text[cursor...])
        return LiveTranscript(text: output, corrections: changes + dictionary, dateDisposition: disposition)
    }

    private static func clean(_ text: String, vocabulary: Vocabulary, language: String?,
                              spokenBreaks: Bool, changes: inout [LiveTranscript.Correction]) -> String {
        // Code, commands, paths and quotes are left exactly as spoken.
        if isTechnical(text, localRules: true) { return text }
        // A word (any run of non-space characters) and the whitespace before it.
        struct Piece {
            var gap: String, word: String
            var core: String, trail: String   // the word without, and its trailing, prose punctuation
            var deleted = false
            var isFiller = false
        }
        let prose = Set(".,;:!?)\"\u{201d}\u{2026}"), pause = Set(".!?\u{2026}"), sentenceEnd = Set(".!?;:\u{2026}")
        var pieces: [Piece] = [], gap = "", word = ""
        func flush() {
            guard !word.isEmpty else { return }
            var core = Substring(word), trail = ""
            while let last = core.last, prose.contains(last) { trail.insert(last, at: trail.startIndex); core.removeLast() }
            pieces.append(Piece(gap: gap, word: word, core: String(core), trail: trail))
            gap = ""; word = ""
        }
        for c in text { if c.isWhitespace { flush(); gap.append(c) } else { word.append(c) } }
        flush()
        let tail = gap
        guard !pieces.isEmpty else { return "" }

        let protected = protectedUm(pieces.map(\.word), language: language)
        // Fillers: whole words, lowercase or Capitalised ("HMM" and "uH" are names),
        // with nothing glued on but commas or a pause ("um,", "uh...", "Um.").
        for index in pieces.indices {
            let piece = pieces[index]
            let spelling = piece.core.prefix(1).lowercased() + piece.core.dropFirst()
            guard fillers.contains(spelling), piece.core.dropFirst() == piece.core.lowercased().dropFirst(),
                  piece.trail.allSatisfy({ ",.!?\u{2026}".contains($0) }) else { continue }
            if protected.contains(index) { continue }
            pieces[index].deleted = true; pieces[index].isFiller = true
        }

        // Stutters: one to four ordinary words said again straight after a comma,
        // dash or filler, in one sentence with no negation ("Do not go, go away."
        // keeps both). Letters only: "1, 1", "x --x" and "fooBar, foobar" are real.
        func ordinary(_ piece: Piece) -> Bool {
            guard let first = piece.core.first, first.isLetter, !isNegation(piece.core) else { return false }
            return piece.core.allSatisfy { $0.isLetter || $0 == "'" || $0 == "\u{2019}" }
        }
        // A spaced hyphen may be a minus ("x - x"), so only a long dash marks a stutter.
        func isDash(_ piece: Piece) -> Bool { ["\u{2014}", "\u{2013}"].contains(piece.word) }
        // A comma alone can join complete clauses or mark emphasis. Only
        // collapse an unfinished fragment ("we, we", "I want to, I want to").
        let unfinished: Set<String> = ["i", "we", "he", "she", "they", "the", "a", "an", "my", "our", "your", "to",
            "and", "but", "or", "because", "if", "their", "i'm", "it's", "we're", "they're", "you're", "he's", "she's"]
        let subjects: Set<String> = ["i", "we", "you", "he", "she", "it", "they"]
        var sentence = [Int](repeating: 0, count: pieces.count), current = 0
        for index in pieces.indices {
            sentence[index] = current
            if pieces[index].trail.contains(where: sentenceEnd.contains) { current += 1 }
        }
        var negated = Set<Int>()
        for index in pieces.indices where isNegation(pieces[index].core) { negated.insert(sentence[index]) }
        var index = 0
        while index < pieces.count {
            var matched = false
            for length in stride(from: 4, through: 1, by: -1) where !matched {
                let first = index..<(index + length)
                guard first.upperBound <= pieces.count, !negated.contains(sentence[index]),
                      first.allSatisfy({ !pieces[$0].deleted && ordinary(pieces[$0]) }),
                      first.dropLast().allSatisfy({ pieces[$0].trail.isEmpty }),
                      ["", ","].contains(pieces[first.upperBound - 1].trail) else { continue }
                var next = first.upperBound
                let ending = pieces[next - 1].core.lowercased().replacingOccurrences(of: "’", with: "'")
                let after = next + length
                let restart = length > 1 && (index == 0 || sentence[index - 1] != sentence[index])
                    && subjects.contains(pieces[index].core.lowercased())
                    && after < pieces.count && sentence[after] == sentence[index]
                var marked = pieces[next - 1].trail == "," && (unfinished.contains(ending) || restart)
                while next < pieces.count, pieces[next].isFiller || isDash(pieces[next]) {
                    if pieces[next].trail.contains(where: sentenceEnd.contains) { break }
                    marked = true; next += 1
                }
                let second = next..<(next + length)
                guard marked, second.upperBound <= pieces.count,
                      second.allSatisfy({ !pieces[$0].deleted && ordinary(pieces[$0]) && sentence[$0] == sentence[index] }),
                      second.dropLast().allSatisfy({ pieces[$0].trail.isEmpty }),
                      zip(first, second).allSatisfy({ pieces[$0.0].core == pieces[$0.1].core }) else { continue }
                for removed in index..<next { pieces[removed].deleted = true }
                index = next; matched = true
            }
            if !matched { index += 1 }
        }
        guard pieces.contains(where: \.deleted) else {
            return spokenEdits(text, phrases: vocabulary.takeBacks, spokenBreaks: spokenBreaks, changes: &changes)
        }

        // A removed filler's pause or sentence end moves to the word before it
        // ("ship it, um." -> "ship it.", "no, um… Tuesday" -> "no… Tuesday") unless
        // that word already ends a sentence; its commas go with it.
        var lastKept: Int?
        for index in pieces.indices {
            if !pieces[index].deleted { lastKept = index; continue }
            guard pieces[index].isFiller, let kept = lastKept else { continue }
            let carried = String(pieces[index].trail.filter(pause.contains))
            let core = pieces[kept].core
            // Remove a paired pause inside a noun phrase or before a named
            // recipient. Keep genuine clause and vocative commas ("eat, Grandma").
            if pieces[index].trail == ",", pieces[kept].trail == ",", index + 1 < pieces.count {
                let prior = core.lowercased()
                let determiner = ["the", "a", "an", "my", "your", "our", "their", "his", "her"].contains(prior)
                let recipient = ["to", "for", "with", "from", "by", "at", "on"].contains(prior)
                    && pieces[index + 1].core.first?.isUppercase == true
                // "meant to, um, call" interrupts an infinitive. Keep clause
                // breaks such as "meant to, um, but forgot" intact.
                let infinitive = prior == "to" && kept > 0 && kept + 1 == index
                    && pieces[kept - 1].word.lowercased() == "meant"
                    && ["ask", "call", "check", "email", "meet", "reply", "send", "tell", "write"]
                        .contains(pieces[index + 1].core)
                if determiner || recipient || infinitive {
                    pieces[kept].word.removeLast()
                    pieces[kept].trail = ""
                }
            }
            guard !carried.isEmpty, !pieces[kept].trail.contains(where: sentenceEnd.contains),
                  let last = core.last, last.isLetter || last.isNumber || last == "%" || last == "'" || last == "\u{2019}"
            else { continue }
            if pieces[kept].trail.hasSuffix(",") { pieces[kept].word.removeLast(); pieces[kept].trail.removeLast() }
            pieces[kept].word += carried; pieces[kept].trail += carried
        }
        // A comma left at the very end by a removed closing filler goes too.
        if let kept = lastKept, kept < pieces.count - 1, pieces[(kept + 1)...].allSatisfy(\.deleted),
           pieces[kept].trail.hasSuffix(","), pieces[kept].word.count > 1 {
            pieces[kept].word.removeLast()
        }
        // Nothing left but punctuation and dashes: the whole thing was filler.
        let content = pieces.filter { !$0.deleted }.contains { piece in
            !["\u{2014}", "\u{2013}"].contains(piece.word) && piece.word.contains { !".,;:!?\u{2026}\"\u{201c}\u{201d}'".contains($0) } }
        guard content else { return "" }

        // Rebuild: a removed word goes with the whitespace before it; the text's
        // opening whitespace stays at the front. (Text with line breaks is technical.)
        // "Okay. Um, the plan" -> "Okay. The plan": a Capitalised filler that opened a
        // sentence passes its capital to a common word after it, never to a command
        // or name ("Uh swift test").
        var result = "", started = false, capital = false, sentenceStart = true
        for piece in pieces {
            if piece.deleted {
                if piece.isFiller, sentenceStart, piece.core.first?.isUppercase == true { capital = true }
                continue
            }
            result += started ? piece.gap : pieces[0].gap
            if capital, capitalisable.contains(piece.core) || piece.core == "did", let first = piece.word.first {
                result += first.uppercased() + piece.word.dropFirst()
            } else {
                result += piece.word
            }
            started = true; capital = false
            sentenceStart = piece.trail.contains(where: pause.contains)
        }
        result += tail
        return spokenEdits(result, phrases: vocabulary.takeBacks, spokenBreaks: spokenBreaks, changes: &changes)
    }
    // A filename can bypass the local pass. Apply the same language and
    // pause rule when deciding whether the model dropped a real word.
    public static func preservesUm(in text: String, output: String, language: String?) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let required = protectedUm(words, language: language).count
        return required == 0 || output.split(whereSeparator: \.isWhitespace).count {
            spokenCore(String($0)).lowercased() == "um"
        } >= required
    }

    private static func protectedUm(_ words: [String], language: String?) -> Set<Int> {
        let english = language.map { $0.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first == "en" }
            ?? words.contains {
                englishClues.contains(spokenCore($0).lowercased().replacingOccurrences(of: "’", with: "'"))
            }
        guard !english else { return [] }
        return Set(words.indices.filter { index in
            let word = words[index]
            guard spokenCore(word).lowercased() == "um" else { return false }
            let dash = index + 1 < words.count && ["-", "—", "–"].contains(words[index + 1])
            return language != nil || (word.count == 2 && !dash)
        })
    }

    private static func spokenCore(_ word: String) -> String {
        strippedTrailing(word, punctuation: ".,;:!?)\"”…")
    }

    private static let englishClues: Set<String> = [
        "the", "we", "you", "they", "this", "that", "think", "should", "would", "could", "please",
        "hello", "world", "run", "runs", "works", "first", "words", "is", "are", "have", "want", "need", "send", "let's",
        "i", "and", "it", "my", "yeah", "with", "what", "your", "they're", "we're", "i'm", "you're",
        "i'll", "we'll", "i've", "it's", "that's", "don't", "can't", "didn't", "she's", "he's"
    ]
    static let capitalisable: Set<String> = functionWords.union(["this", "these", "those", "there", "here", "hello",
        "hey", "hi", "okay", "ok", "yeah", "yes", "no", "thanks", "please", "what", "when", "where", "why", "how", "let's",
        "maybe", "also", "well", "now", "first", "basically", "actually", "send", "call", "book", "tell",
        "give", "bring", "remind", "schedule", "meet", "ask", "email", "write", "check", "make", "pay"])

    public enum Verdict: Equatable, Sendable {
        case accepted
        case rejected(String)
    }
    // Fixed rejection codes: never built from transcript or model text, so they
    // are safe to log.
    public static let rejectionCodes: Set<String> = ["empty", "question answered", "too long",
                                                     "added words", "dropped words", "technical text"]
    // Longest input the aligner accepts (a 60-second dictation is about 250 words).
    public static let alignmentLimit = 600
    static let softPhrases: [[String]] = [["you", "know"], ["i", "mean"], ["like"], ["so"], ["actually"], ["basically"]]

    // The real control against a model answering, obeying or rewriting what was
    // said. The model may only remove words and fix punctuation and capitals; it
    // may never add or change a word. Every removed word must be one of:
    //   - a filler sound (um, uh),
    //   - "like", "so", "you know", "I mean" set off by commas as a filler,
    //   - a stutter: ordinary words repeating their neighbour.
    //   - a take-back: at most eight words, then one of the user's take-back
    //     phrases set off by a pause, then what they said instead (TakeBack).
    // Other self-corrections ("three, no, four") are kept: by shape alone they
    // can't be told from "Jordan, sorry, I'm late". Outside a take-back, digits,
    // signs and negations are never removed.
    // Anything else keeps the rule-cleaned text.
    // removeOnly: dotted and path words in a sentence count as prose (isCodeShaped); they keep their
    // bytes and may only gain trailing punctuation. Smart mode calls this without it.
    public static func judge(raw spoken: String, output: String, vocabulary: Vocabulary, removeOnly: Bool = false) -> Verdict {
        // Dictionary fixes are the user's own corrections, so judge against them applied.
        let raw = tokens(vocabulary.apply(spoken))
        let protected = removeOnly ? Set(raw.map(\.word).filter(isProtectedWord)) : []
        var out = tokens(output).map(\.word).map { word in
            guard !protected.isEmpty, !protected.contains(word) else { return word }
            let bare = strippedTrailing(word)
            return protected.contains(bare) ? bare : word
        }
        // A filename ending the sentence: its full stop is sentence punctuation, which may become a question mark.
        if let spokenLast = raw.last?.word, protected.contains(spokenLast), let last = out.last, last != spokenLast,
           strippedTrailing(spokenLast) != spokenLast, strippedTrailing(last) == strippedTrailing(spokenLast), strippedTrailing(last) != last {
            out[out.count - 1] = spokenLast
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Technical text is never rewritten, and prose never gains code characters.
        let rawTechnical = removeOnly ? isCodeShaped(vocabulary.apply(spoken)) : isTechnical(vocabulary.apply(spoken))
        if rawTechnical {
            return trimmed == vocabulary.apply(spoken).trimmingCharacters(in: .whitespacesAndNewlines)
                ? .accepted : .rejected("technical text")
        }
        let outputCode = removeOnly ? withoutProtected(output, protected) : output
        if isTechnical(outputCode) { return .rejected("added words") }
        guard raw.count <= alignmentLimit, out.count <= alignmentLimit else { return .rejected("too long") }
        if trimmed.isEmpty {
            return raw.allSatisfy { fillers.contains($0.word) } ? .accepted : .rejected("empty")
        }
        let rawText = vocabulary.apply(spoken)
        if rawText.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?"), !trimmed.hasSuffix("?") {
            return .rejected("question answered")
        }
        for gap in gaps(raw.map(\.word), out) {
            if !gap.inserted.isEmpty { return .rejected("added words") }
            if !removable(gap.deleted, in: raw, spoken: removeOnly),
               !TakeBack.isTakeBack(gap.deleted, in: raw, phrases: vocabulary.takeBacks) { return .rejected("dropped words") }
        }
        return .accepted
    }

    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand",
        "million", "billion"
    ]
    static func number(_ word: String) -> Bool {
        numberWords.contains(word) || word.contains(where: \.isNumber)
    }
    private static let colours: Set<String> = [
        "blue", "green", "yellow", "red", "orange", "black", "white", "grey", "gray", "pink", "purple", "brown"
    ]

    static let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    static let dates = weekdays.union(["today", "tomorrow", "yesterday", "tonight", "january", "february",
        "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"])

    // A word as spoken, with the punctuation either side of it in the transcript.
    struct Token: Equatable {
        let word: String
        let commaBefore: Bool    // a comma or dash right before it
        let commaAfter: Bool     // a comma or dash right after it
        let sentenceBefore: Bool // the start of a sentence (or of the text)
        let sentenceAfter: Bool  // the end of a sentence (or of the text)
    }
    // Words as written between spaces, so URLs, identifiers, symbols and numbers
    // stay whole ("https://x.com", "123abc", "¥25", "1,000", ".env", "--"); only
    // punctuation at a word's outer edges is stripped and remembered as pauses.
    static func tokens(_ text: String) -> [Token] {
        let normal = text
        // Prose punctuation only; brackets and braces are code and stay in the word.
        let leading = Set("(\"\u{201c}")
        let trailing = Set(".,;:!?)\"\u{201d}\u{2026}")
        let dashes = Set("\u{2014}\u{2013}-")
        struct Chunk { var word: String; var before: String; var after: String }
        var chunks: [Chunk] = []
        var pending = ""   // punctuation seen since the last word (lone dashes, quotes)
        for raw in normal.split(whereSeparator: \.isWhitespace).map(String.init) {
            var word = Substring(raw)
            var before = "", after = ""
            while let first = word.first, leading.contains(first) { before.append(first); word.removeFirst() }
            while let last = word.last, trailing.contains(last) { after.insert(last, at: after.startIndex); word.removeLast() }
            // A lone long dash, comma, full stop or ellipsis is a pause; any other symbol
            // ("-" as in "x - y", "!", "--", "!=", "[", "()") is a word that must come back exactly.
            if word.isEmpty && raw.allSatisfy({ ",.\u{2026}\"\u{201c}\u{201d}".contains($0) })
                || word.count == 1 && word.allSatisfy(dashes.contains) && raw != "-" {
                pending += raw; continue
            }
            // Ordinary words may change case and surrounding punctuation. Anything
            // else (URLs, code, identifiers, symbols) must come back exactly.
            // An empty remainder ("()") is a symbol, not a plain word.
            let plain = !word.isEmpty && (word.allSatisfy { $0.isLetter || $0 == "'" || $0 == "\u{2019}" }
                || word.allSatisfy(\.isNumber))
            // Plain words compare case- and apostrophe-insensitively; technical ones
            // exactly as written. Surrounding punctuation still marks pauses ("Send $5.").
            // Only a lowercase or Capitalised word may change case; "iOS", "fooBar",
            // "NASA" must come back exactly as spelled.
            let caseFree = word.dropFirst().allSatisfy { !$0.isUppercase }
            let apostrophes = word.replacingOccurrences(of: "\u{2019}", with: "'")
            word = !plain ? Substring(raw) : caseFree ? Substring(apostrophes.lowercased()) : Substring(apostrophes)
            // Punctuation between two words counts as a pause on both sides of it.
            if !chunks.isEmpty { chunks[chunks.count - 1].after += pending } else { before = pending + before }
            pending = ""
            chunks.append(Chunk(word: String(word), before: before, after: after))
        }
        if !chunks.isEmpty { chunks[chunks.count - 1].after += pending }
        func comma(_ gap: String) -> Bool { gap.contains(where: { ",\u{2014}\u{2013}-".contains($0) }) }
        func stop(_ gap: String) -> Bool { gap.contains(where: { ".!?;:\u{2026}".contains($0) }) }
        return chunks.enumerated().map { position, chunk in
            let before = position == 0 ? chunk.before : chunks[position - 1].after + chunk.before
            let after = position + 1 < chunks.count ? chunk.after + chunks[position + 1].before : chunk.after
            return Token(word: chunk.word, commaBefore: comma(before), commaAfter: comma(after),
                         sentenceBefore: position == 0 || stop(before),
                         sentenceAfter: position + 1 == chunks.count || stop(after))
        }
    }

    // One run of differences between two aligned (matching) words.
    struct Gap { let deleted: Range<Int>; let inserted: [String] }

    // Soft fillers in text with no commas, which is how speech usually arrives. The neighbouring
    // words decide: "tell me like how many" loses "like"; "I like you" and "I mean it" never do.
    private static func spokenFiller(_ phrase: [String], at index: Int, in raw: [Token]) -> Bool {
        let previous = index > 0 ? raw[index - 1].word : nil
        let after = index + phrase.count
        let next = after < raw.count ? raw[after].word : nil
        let ending = after == raw.count || raw[after - 1].sentenceAfter
        let starting = raw[index].sentenceBefore || previous.map(openers.contains) == true
        // Unpunctuated comparisons, intensifiers and questions are content
        // by default. Allow only familiar filler frames in the same sentence.
        func follows(_ words: [String]) -> Bool {
            guard !ending, after + words.count <= raw.count else { return false }
            let run = raw[after..<(after + words.count)]
            return run.map(\.word) == words && !run.dropLast().contains(where: \.sentenceAfter)
        }
        func precedes(_ words: [String]) -> Bool {
            guard index >= words.count else { return false }
            let run = raw[(index - words.count)..<index]
            return run.map(\.word) == words && !run.contains(where: \.sentenceAfter)
        }
        func introducesThought(_ prefix: [String] = []) -> Bool {
            follows(prefix + ["i", "think"]) || follows(prefix + ["we", "think"])
                || follows(prefix + ["i", "was", "thinking"]) || follows(prefix + ["we", "were", "thinking"])
        }
        switch phrase {
        case ["like"]:
            return (starting && introducesThought())
                || (precedes(["tell", "me"]) && (follows(["how", "many"]) || follows(["how", "much"])))
                || (precedes(["to", "do", "is"]) && !ending
                    && next.map { ["build", "make", "send", "get", "check", "finish", "start"].contains($0) } == true)
                || (precedes(["need"]) && !ending && next.map(number) == true)
        case ["so"]:
            return starting && (introducesThought() || introducesThought(["like"]) || introducesThought(["basically"]))
        case ["i", "mean"]: return starting && next.map { !meanKeepsBefore.contains($0) } ?? false
        case ["you", "know"]:
            return (starting && introducesThought())
                || (ending && (precedes(["next", "week"]) || precedes(["last", "week"])))
        case ["actually"], ["basically"]: return starting
        default: return false
        }
    }
    private static let openers: Set<String> = ["okay", "ok", "yeah", "right", "well", "so", "like", "hey", "basically", "actually"]
    private static let meanKeepsBefore: Set<String> = ["it", "that", "this", "what", "to", "business", "well", "you", "is"]

    private static func removable(_ run: Range<Int>, in raw: [Token], spoken: Bool = false) -> Bool {
        if run.isEmpty { return true }
        if isRepeat(run, in: raw, spoken: spoken) { return true }
        var index = run.lowerBound
        while index < run.upperBound {
            let token = raw[index]
            if fillers.contains(token.word) { index += 1; continue }
            // A soft filler counts only where commas set it off: "So, like, I" not "I like it".
            if let phrase = softPhrases.first(where: { phrase in
                index + phrase.count <= run.upperBound && raw[index..<(index + phrase.count)].map(\.word) == phrase }) {
                let first = raw[index], last = raw[index + phrase.count - 1]
                if last.commaAfter && (first.commaBefore || first.sentenceBefore) { index += phrase.count; continue }
                if spoken, spokenFiller(phrase, at: index, in: raw) { index += phrase.count; continue }
            }
            return false
        }
        return true
    }
    static let functionWords: Set<String> = ["the", "a", "an", "i", "we", "you", "he", "she", "they", "it", "to",
        "and", "but", "or", "so", "of", "in", "on", "at", "for", "with", "is", "was", "are", "be", "that", "this",
        "my", "our", "your", "if", "then", "just", "can", "will", "would", "i'm", "it's"]
    // Text that reads as code, a command, a path or a quotation rather than prose:
    // a line break or tab, a code character, a quote mark (not an apostrophe inside
    // a word), a standalone symbol ("!", "--"), a dotted name or number ("readme.md",
    // ".env", "3.5", "../config") or a flag ("-x"). Cleanup leaves it exactly as spoken.
    // The remove-only rule: like isTechnical, except a filename or path inside a sentence is prose.
    // Quotes, brackets, flags, URLs and line breaks stay code, are never sent and are left as spoken.
    public static func isCodeShaped(_ text: String) -> Bool {
        guard isTechnical(text) else { return false }
        if text.contains(where: { $0.isNewline || $0 == "\t" }) || text.contains("://") { return true }
        return isTechnical(withoutProtected(text, nil))
    }
    private static func strippedTrailing(_ word: String, punctuation: String = ".,:!?") -> String {
        var bare = Substring(word)
        while let last = bare.last, punctuation.contains(last) { bare.removeLast() }
        return String(bare)
    }
    // "README.md?", ".env", "5.5", "src/App.swift", "/tmp/build.", "and/or".
    static func isProtectedWord(_ word: String) -> Bool {
        let bare = strippedTrailing(word)
        guard !bare.contains("://"), !bare.hasPrefix("-") else { return false }
        let dotted = /^\.?[\w-]+(\.[\w-]+)*$/, path = /^[~.]?\/?[\w.-]+(\/[\w.-]+)+\/?$/
        return (bare.contains(".") && bare.wholeMatch(of: dotted) != nil) || bare.wholeMatch(of: path) != nil
    }
    // nil: every protected-looking word. A set: only the input's own, with allowed trailing punctuation.
    private static func withoutProtected(_ text: String, _ only: Set<String>?) -> String {
        guard !text.contains(where: \.isNewline) else { return text }
        return text.split(whereSeparator: \.isWhitespace).map(String.init).filter { word in
            guard let only else { return !isProtectedWord(word) }
            return !only.contains { strippedTrailing($0) == strippedTrailing(word) }
        }.joined(separator: " ")
    }
    public static func isTechnical(_ text: String) -> Bool {
        isTechnical(text, localRules: false)
    }
    // Keep the provider gate unchanged. Only the local pass can clean around
    // prices and clock abbreviations. Shell variables and versions stay literal.
    static func isTechnical(_ text: String, localRules: Bool) -> Bool {
        if text.contains(where: { $0.isNewline || "\t`|&{}[]<>=\\/*#~^_;\"\u{201c}\u{201d}()".contains($0) }) { return true }
        let proseSentence = text.first(where: { !$0.isWhitespace })?.isUppercase == true
            && text.trimmingCharacters(in: .whitespacesAndNewlines).last.map { ".!?".contains($0) } == true
            && text.split(whereSeparator: \.isWhitespace).count >= 4
        for piece in text.split(whereSeparator: \.isWhitespace) {
            if localRules, piece.contains("$") || piece.contains(".") {
                let bare = strippedTrailing(String(piece))
                if ["a.m", "p.m"].contains(bare.lowercased())
                    || bare.wholeMatch(of: /[$€£¥][0-9]+(,[0-9]{3})*(\.[0-9]{2})?/) != nil { continue }
            }
            if piece.contains("$") { return true }
            let word = Array(piece)
            for (index, c) in word.enumerated() where "'\u{2018}\u{2019}".contains(c) {
                let inside = index > 0 && index < word.count - 1 && word[index - 1].isLetter && word[index + 1].isLetter
                let pluralPossessive = proseSentence && index > 1 && word[index - 1].lowercased() == "s"
                    && word[..<index].allSatisfy(\.isLetter)
                    && word[(index + 1)...].allSatisfy { ",.!?:;".contains($0) }
                if !inside && !pluralPossessive { return true }
            }
            if !word.contains(where: { $0.isLetter || $0.isNumber }),
               !(word.allSatisfy { ",.\u{2026}".contains($0) } || ["-", "\u{2014}", "\u{2013}"].contains(String(piece))) { return true }
            for index in word.indices.dropFirst().dropLast() where word[index] == "."
                && (word[index - 1].isLetter || word[index - 1].isNumber)
                && (word[index + 1].isLetter || word[index + 1].isNumber) { return true }
            let dots = word.prefix { $0 == "." }.count
            if (1...2).contains(dots), dots < word.count, word[dots].isLetter || word[dots].isNumber { return true }
            if word.first == "-", word.count > 1, word[1].isLetter || word[1] == "-" { return true }
        }
        return false
    }
    static func isNegation(_ word: String) -> Bool {
        // A dash glued on doesn't hide it either: "not—ever", "Don't—".
        let parts = word.split(whereSeparator: { "\u{2014}\u{2013}-".contains($0) })
        if parts.count > 1 || parts.first.map({ $0.count != word.count }) == true {
            return parts.contains { isNegation(String($0)) }
        }
        // Quotes or brackets around it don't change what it means: "Do 'not' go", "[not]".
        let word = word.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: "'\u{2018}\"\u{201c}\u{201d}[]{}()"))
        return ["not", "no", "never", "nothing", "none", "nobody", "neither", "nor", "cannot"].contains(word)
            || word.hasSuffix("n't")
    }
    // "the the" or "I want to, I want to": ordinary words repeating their neighbour.
    private static func isRepeat(_ run: Range<Int>, in raw: [Token], spoken: Bool = false) -> Bool {
        let length = run.count
        let words = raw[run].map(\.word)
        // Only ordinary words stutter: numbers, file names and flags repeat for real.
        guard length > 0, words.allSatisfy({ $0.allSatisfy { $0.isLetter || $0 == "'" } }),
              !words.contains(where: isNegation) else { return false }
        // Never inside a sentence that negates: "Do not go, go away."
        var first = run.lowerBound, last = run.upperBound - 1
        while first > 0, !raw[first].sentenceBefore { first -= 1 }
        while last < raw.count - 1, !raw[last].sentenceAfter { last += 1 }
        let small = words.allSatisfy(functionWords.contains)
        // Spoken "the the the" is a stutter even in a sentence with a "nobody" further along.
        let sameSmallWord = spoken && small && Set(words).count == 1
            && (run.upperBound < raw.count && raw[run.upperBound].word == words[0] || run.lowerBound > 0 && raw[run.lowerBound - 1].word == words[0])
        guard sameSmallWord || !raw[first...last].contains(where: { isNegation($0.word) }) else { return false }
        // A bare repeat ("diff Makefile Makefile") may be meant: unless the words are
        // small, a comma or dash must sit between the removed run and its twin.
        // The run and its twin must be in one sentence: "I will. I will." is two.
        func oneSentence(_ span: ClosedRange<Int>) -> Bool {
            span.lowerBound >= span.upperBound || !raw[span.lowerBound..<span.upperBound].contains(where: \.sentenceAfter)
        }
        func repeats(_ twin: Range<Int>, separatedAt boundary: Int) -> Bool {
            guard twin.lowerBound >= 0, twin.upperBound <= raw.count,
                  raw[twin].map(\.word) == words,
                  oneSentence(min(run.lowerBound, twin.lowerBound)...(max(run.upperBound, twin.upperBound) - 1))
            else { return false }
            return small || raw[boundary].commaAfter
        }
        // The kept twin after the run (boundary: the run's last word) or before it.
        if repeats(run.upperBound..<(run.upperBound + length), separatedAt: run.upperBound - 1) { return true }
        if run.lowerBound >= length, repeats((run.lowerBound - length)..<run.lowerBound, separatedAt: run.lowerBound - 1) {
            return true
        }
        // "the the the" -> "the": every removed word equals the kept neighbour.
        if small, Set(words).count == 1 {
            if run.upperBound < raw.count, raw[run.upperBound].word == words[0],
               oneSentence(run.lowerBound...run.upperBound) { return true }
            if run.lowerBound > 0, raw[run.lowerBound - 1].word == words[0],
               oneSentence((run.lowerBound - 1)...(run.upperBound - 1)) { return true }
        }
        return false
    }

    // Aligns the two word lists (longest common subsequence, bounded by
    // alignmentLimit) and returns the runs between matching words.
    static func gaps(_ a: [String], _ b: [String]) -> [Gap] {
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var result: [Gap] = [], i = 0, j = 0, start = 0, inserted: [String] = []
        func close() {
            if start < i || !inserted.isEmpty { result.append(Gap(deleted: start..<i, inserted: inserted)) }
            inserted = []
        }
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] { close(); i += 1; j += 1; start = i }
            else if j >= b.count || (i < a.count && table[i + 1][j] >= table[i][j + 1]) { i += 1 }
            else { inserted.append(b[j]); j += 1 }
        }
        close()
        return result
    }
}

extension TranscriptCleanup {
    static let restrictions: Set<String> = [
        "only", "unless", "without", "except", "excluding", "neither", "nor", "none", "never",
        "hardly", "barely", "solely", "exclusively", "just", "until", "before", "after",
        "under", "over", "above", "below", "less", "more", "least", "most", "maximum", "minimum",
        "avoid", "prohibit", "forbid", "cannot", "dont", "cant", "wont", "mustnt", "shouldnt"
    ]

    // A partial replacement can attach an old restriction to a new value,
    // including when a repeated lead-in starts just after the restriction.
    // Block partial edits. Ignore a "no" belonging to a cue itself.
    private static func restrictedCues(_ words: [SpokenWord], keys: [String], cues: [[String]]) -> Set<Int> {
        guard !cues.isEmpty else { return [] }
        var restricted = Set<Int>()
        var scopes: [Int: ClosedRange<Int>] = [:]
        var sentence = 0, i = 0
        while i < keys.count {
            if let cue = cues.first(where: { keys[i...].starts(with: $0) }) {
                let start = i
                let first = i > 0 && words[i - 1].stop ? sentence - 1 : sentence
                i += cue.count
                if words[i - 1].stop { sentence += 1 }
                scopes[start] = first...sentence
            } else {
                if isNegation(keys[i]) || restrictions.contains(keys[i]) { restricted.insert(sentence) }
                if words[i].stop { sentence += 1 }
                i += 1
            }
        }
        return Set(scopes.compactMap { index, scope in scope.contains(where: restricted.contains) ? index : nil })
    }

    // An enumerated list can itself be the dictated content.
    private static let ordinalSuccessor = ["first": "second", "second": "third"]
    private static let breakModifiers: Set<String> = [
        "a", "an", "the", "this", "that", "our", "my", "your", "their", "his", "her", "its", "another",
        "each", "every", "one", "no", "any", "some", "brand", "next", "first", "second"
    ]

    static func breakCommand(previous: String?, unit: String, following: String?) -> Bool {
        guard ["line", "paragraph"].contains(unit) else { return false }
        if let following, ["of", "item", "items"].contains(following) { return false }
        guard let previous, breakModifiers.contains(previous) else { return true }
        return following != nil && ordinalSuccessor[previous] == following
    }

    private struct SpokenWord {
        var gap: String
        var text: String
        let key: String
        var stop: Bool { text.last.map { ".!?".contains($0) } == true }
        var pause: Bool { stop || text.last.map { ",—".contains($0) } == true }
        var bare: String { String(text.dropLast(pause ? 1 : 0)) }
    }

    private static func isClockHour(_ word: String) -> Bool {
        if let n = Int(word) { return String(n) == word && (1...12).contains(n) }
        return ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
                "ten", "eleven", "twelve"].contains(word)
    }

    private static func spokenEdits(_ text: String, phrases: [String], spokenBreaks: Bool,
                                    changes: inout [LiveTranscript.Correction]) -> String {
        let cues = phrases.map(TakeBack.words).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        guard !cues.isEmpty || (spokenBreaks && text.localizedCaseInsensitiveContains("new")) else { return text }
        var cursor = text.startIndex
        let words = text.split(whereSeparator: \.isWhitespace).map { word in
            defer { cursor = word.endIndex }
            return SpokenWord(gap: String(text[cursor..<word.startIndex]), text: String(word),
                              key: word.trimmingCharacters(in: .punctuationCharacters).lowercased())
        }
        let keys = words.map(\.key)
        // Only the unambiguous time pattern "at 2 actually 3" admits this extra cue.
        // Keep ordinary "actually" and custom cue lists untouched.
        let timeRestart = phrases == TakeBack.defaults && keys.contains("actually")
        let restricted = restrictedCues(words, keys: keys, cues: timeRestart ? cues + [["actually"]] : cues)
        // Match against the corrected prefix, so another correction can take
        // back the value just supplied without reinterpreting earlier cues.
        var kept: [SpokenWord] = []
        var i = 0
        while i < words.count {
            if timeRestart, keys[i] == "actually", i + 1 < words.count, kept.count >= 2,
               kept[kept.count - 2].key == "at", !kept[kept.count - 2].pause,
               !kept[kept.count - 1].stop, !words[i].stop, !restricted.contains(i),
               isClockHour(kept[kept.count - 1].key), isClockHour(keys[i + 1]),
               i + 2 == words.count || words[i + 1].stop || ["am", "pm"].contains(keys[i + 2]) {
                let original = kept.removeLast()
                var revised = words[i + 1]
                revised.gap = original.gap
                kept.append(revised)
                changes.append(.init(original: original.bare, replacement: revised.bare))
                i += 2
                continue
            }
            guard let last = kept.last, let cue = cues.first(where: { keys[i...].starts(with: $0) }),
                  !words[i..<(i + cue.count - 1)].contains(where: \.stop) else {
                kept.append(words[i]); i += 1; continue
            }
            let next = i + cue.count
            let scratch = cue == ["scratch", "that"]
            let whole = scratch && last.stop && (words[next - 1].stop || (next == words.count && !words[next - 1].pause))
            if !whole && restricted.contains(i) { kept.append(words[i]); i += 1; continue }
            let standalone = scratch && last.pause && (next == words.count || words[next - 1].pause)
            if whole || (standalone && next == words.count) {
                let boundary = kept.dropLast().lastIndex { whole ? $0.stop : $0.pause }
                let start = boundary.map { $0 + 1 } ?? 0
                let original = kept[start...].map(\.text).joined(separator: " ")
                kept.removeSubrange(start...)
                if next == words.count, let tail = kept.last, tail.pause && !tail.stop {
                    kept[kept.count - 1].text = tail.bare + "."
                }
                changes.append(.init(original: original, replacement: ""))
                i = next
                continue
            }
            guard next < words.count else { kept.append(words[i]); i += 1; continue }
            let new = words[next]
            // "I meant to say" is ordinary prose, not a second recipient.
            if cue == ["i", "meant"], ["to", "at"].contains(new.key) {
                kept.append(words[i]); i += 1; continue
            }
            let old = last.key
            var remove = 0, skip = 0, count = 1
            if standalone {
                // A complete amount or date may span a unit or a preposition.
                let lead = ["on", "at", "for", "by"].contains(new.key) ? 1 : 0
                if next + lead < words.count, dates.contains(keys[next + lead]), dates.contains(old) {
                    remove = 1
                    if lead == 1, kept.count > 1, kept[kept.count - 2].key == new.key { skip = 1 }
                    count = 1 + lead - skip
                    if next + lead + 1 < words.count, !words[next + lead].pause,
                       ["morning", "afternoon", "evening", "night"].contains(keys[next + lead + 1]) { count += 1 }
                } else if kept.count >= 2, next + 1 < words.count, number(new.key),
                          number(kept[kept.count - 2].key), old == keys[next + 1],
                          !kept[kept.count - 2].pause, !new.pause {
                    remove = 2
                    count = 2
                }
            }
            if remove == 0 && last.pause {
                for size in 1...TakeBack.maxDropped where size < kept.count && next + size < words.count {
                    let lead = kept.dropLast().suffix(size)
                    let repeatedVerb = size == 1 && ["call", "email", "message", "text"].contains(new.key)
                        && !last.stop && (!words[next - 1].stop || words[next - 1].text.last == ".")
                        && last.bare.first?.isUppercase == true && last.bare.allSatisfy(\.isLetter)
                        && words[next + size].bare.first?.isUppercase == true
                        && words[next + size].bare.allSatisfy(\.isLetter)
                        && !functionWords.contains(old) && !functionWords.contains(keys[next + size])
                    if lead.map(\.key).elementsEqual(keys[next..<(next + size)]),
                       !lead.contains(where: \.pause), !words[next..<(next + size)].contains(where: \.pause),
                       size >= 2 || repeatedVerb || ["at", "to", "for", "on"].contains(new.key) {
                        remove = 1
                        skip = size
                    }
                }
            }
            let paired = (dates.contains(old) && dates.contains(new.key)) || (number(old) && number(new.key))
                || (colours.contains(old) && colours.contains(new.key))
            let names = last.pause && words[next - 1].text.last == ","
                && last.text.first?.isUppercase == true && new.text.first?.isUppercase == true
                && !functionWords.contains(new.key) && !functionWords.contains(old)
                && !dates.contains(old) && !dates.contains(new.key)
            if remove == 0 && (paired || names) { remove = 1 }
            guard remove > 0, !old.isEmpty, !isNegation(old), !isNegation(keys[next + skip]),
                  !keys[next + skip].isEmpty else { kept.append(words[i]); i += 1; continue }
            let from = kept.count - remove
            let replacement = next + skip
            let end = replacement + count
            var revised = Array(words[replacement..<end])
            revised[0].gap = kept[from].gap
            if last.text.last == "?", revised[count - 1].text.last == "." {
                revised[count - 1].text = revised[count - 1].bare + "?"
            }
            changes.append(.init(original: kept[from...].map(\.bare).joined(separator: " "),
                                 replacement: revised.map(\.bare).joined(separator: " ")))
            kept.replaceSubrange(from..., with: revised)
            i = end
        }
        var result = "", capitalise = false
        i = 0
        while i < kept.count {
            let word = kept[i]
            if spokenBreaks, word.key == "new", i + 1 < kept.count, !word.pause,
               breakCommand(previous: i == 0 || kept[i - 1].stop ? nil : kept[i - 1].key,
                            unit: kept[i + 1].key, following: i + 2 < kept.count ? kept[i + 2].key : nil) {
                result += kept[i + 1].key == "line" ? "\n" : "\n\n"
                capitalise = true
                i += 2
            } else {
                if capitalise { result += word.text.prefix(1).uppercased() + word.text.dropFirst() }
                else { result += (i == 0 ? words[0].gap : word.gap) + word.text }
                capitalise = false
                i += 1
            }
        }
        return kept.isEmpty ? "" : result + text[cursor...]
    }

    public static func atCaret(_ text: String, before: String, after: String) -> String {
        guard !text.isEmpty, !isTechnical(text) else { return text }
        var result = text
        let previous = before.last(where: { !$0.isWhitespace })
        if let first = result.first {
            let opener = result.prefix { $0.isLetter }.lowercased()
            if before.last?.isNewline == true || previous.map({ ".!?".contains($0) }) == true {
                result = first.uppercased() + result.dropFirst()
            } else if previous != nil, opener != "i", capitalisable.contains(opener),
                      result.dropFirst().first?.isLowercase == true {
                result = first.lowercased() + result.dropFirst()
            }
            if let last = before.last, !last.isWhitespace, !"([{/".contains(last),
               !first.isWhitespace, !",.!?;:)".contains(first) { result = " " + result }
        }
        if let first = after.first, first.isLowercase, result.last == "." { result.removeLast() }
        if let first = after.first, first.isLetter || first.isNumber,
           result.last?.isWhitespace == false { result += " " }
        return result
    }
}

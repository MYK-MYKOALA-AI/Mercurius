//! Removes "um" and stutters without a language model. A port of
//! `TranscriptCleanup.rules` in `Sources/CursusCore/TranscriptCleanup.swift`; change
//! both together. `Tests/Shared/cleanup-cases.json` holds them to the same results.

use crate::vocabulary::Vocabulary;
use std::collections::HashSet;

const FILLERS: [&str; 6] = ["um", "umm", "uh", "uhh", "erm", "hmm"];
/// Common words that take over the capital of a removed "Um". Never a command or a name.
const CAPITALISABLE: [&str; 59] = [
    "the", "a", "an", "i", "we", "you", "he", "she", "they", "it", "to", "and", "but", "or", "so",
    "of", "in", "on", "at", "for", "with", "is", "was", "are", "be", "that", "this", "my", "our",
    "your", "if", "then", "just", "can", "will", "would", "i'm", "it's", "these", "those", "there",
    "here", "hello", "hey", "hi", "okay", "ok", "yeah", "yes", "thanks", "please", "what", "when",
    "where", "why", "how", "let's", "maybe", "also",
];
const CAPITALISABLE_ADVERBS: [&str; 5] = ["well", "now", "first", "basically", "actually"];
const NEGATIONS: [&str; 9] =
    ["not", "no", "never", "nothing", "none", "nobody", "neither", "nor", "cannot"];

const PROSE: &str = ".,;:!?)\"\u{201d}\u{2026}";
const PAUSE: &str = ".!?\u{2026}";
const SENTENCE_END: &str = ".!?;:\u{2026}";

fn has_any(text: &str, set: &str) -> bool {
    text.chars().any(|c| set.contains(c))
}
fn is_long_dash(word: &str) -> bool {
    word == "\u{2014}" || word == "\u{2013}"
}
fn is_apostrophe(c: char) -> bool {
    c == '\'' || c == '\u{2019}'
}

/// A word and the white space before it.
struct Piece {
    gap: String,
    word: String,
    /// `word` without its trailing prose punctuation, and that punctuation.
    core: String,
    trail: String,
    deleted: bool,
    filler: bool,
}

impl Piece {
    fn new(gap: String, word: String) -> Self {
        let core = word.trim_end_matches(|c| PROSE.contains(c)).to_string();
        let trail = word[core.len()..].to_string();
        let filler = is_filler(&core) && trail.chars().all(|c| ",.!?\u{2026}".contains(c));
        Self { gap, word, core, trail, deleted: filler, filler }
    }
    /// Letters only: "1, 1" and "fooBar, foobar" are meant.
    fn ordinary(&self) -> bool {
        self.core.chars().next().is_some_and(char::is_alphabetic)
            && !is_negation(&self.core)
            && self.core.chars().all(|c| c.is_alphabetic() || is_apostrophe(c))
    }
    fn ends_sentence(&self) -> bool {
        has_any(&self.trail, SENTENCE_END)
    }
}

/// Lowercase or Capitalised only: "HMM" and "uH" are names.
fn is_filler(core: &str) -> bool {
    let mut chars = core.chars();
    let Some(first) = chars.next() else { return false };
    let spelling: String = first.to_lowercase().chain(chars).collect();
    FILLERS.contains(&spelling.as_str())
}

pub fn clean(text: &str, vocabulary: &Vocabulary, language: Option<&str>) -> String {
    // Code, commands, paths and quotes are left exactly as spoken.
    if technical_text(text, true) {
        return vocabulary.apply(text);
    }
    let (mut pieces, tail) = split(text);
    if pieces.is_empty() {
        return String::new();
    }
    // Parakeet supplies no language here. Require English wording or a marked pause.
    let english = match language {
        Some(tag) => tag.split(['-', '_']).next().is_some_and(|s| s.eq_ignore_ascii_case("en")),
        None => pieces.iter().any(|p| english_clue(&p.core)),
    };
    if !english {
        for i in 0..pieces.len() {
            let dash = pieces.get(i + 1).is_some_and(|p| p.word == "-" || is_long_dash(&p.word));
            let marked = !pieces[i].trail.is_empty() || dash;
            if pieces[i].core.eq_ignore_ascii_case("um") && (language.is_some() || !marked) {
                pieces[i].filler = false;
                pieces[i].deleted = false;
            }
        }
    }
    mark_stutters(&mut pieces);
    if !pieces.iter().any(|p| p.deleted) {
        return vocabulary.apply(text);
    }
    move_punctuation(&mut pieces);
    let content = pieces.iter().filter(|p| !p.deleted).any(|p| {
        !is_long_dash(&p.word)
            && p.word.chars().any(|c| !".,;:!?\u{2026}\"\u{201c}\u{201d}'".contains(c))
    });
    if !content {
        return String::new();
    }
    vocabulary.apply(&(join(&pieces) + &tail))
}

fn english_clue(word: &str) -> bool {
    let clues = "the we you they this that think should would could please hello world run runs";
    let more = "works first words is are have want need send let's";
    let short = "i and it my yeah with what your they're we're i'm you're";
    let contractions = "i'll we'll i've it's that's don't can't didn't she's he's";
    let lower = word.to_lowercase().replace('’', "'");
    let groups = [clues, more, short, contractions];
    groups.iter().any(|line| line.split_whitespace().any(|s| s == lower))
}

fn split(text: &str) -> (Vec<Piece>, String) {
    let (mut pieces, mut gap, mut word) = (Vec::new(), String::new(), String::new());
    for c in text.chars() {
        if !c.is_whitespace() {
            word.push(c);
            continue;
        }
        if !word.is_empty() {
            pieces.push(Piece::new(std::mem::take(&mut gap), std::mem::take(&mut word)));
        }
        gap.push(c);
    }
    if !word.is_empty() {
        pieces.push(Piece::new(std::mem::take(&mut gap), word));
    }
    (pieces, gap)
}

/// One to four ordinary words said again straight after a comma, dash or filler, in one
/// sentence with no negation ("Do not go, go away." keeps both).
fn mark_stutters(pieces: &mut [Piece]) {
    let mut sentence = Vec::with_capacity(pieces.len());
    let (mut current, mut negated) = (0, HashSet::new());
    for piece in pieces.iter() {
        sentence.push(current);
        if is_negation(&piece.core) {
            negated.insert(current);
        }
        if piece.ends_sentence() {
            current += 1;
        }
    }
    let mut index = 0;
    while index < pieces.len() {
        let twin = (!negated.contains(&sentence[index]))
            .then(|| (1..=4).rev().find_map(|n| find_twin(pieces, &sentence, index, n)))
            .flatten();
        match twin {
            Some(twin) => {
                pieces[index..twin].iter_mut().for_each(|p| p.deleted = true);
                index = twin;
            }
            None => index += 1,
        }
    }
}

/// Where the `length` words at `start` are said a second time, if they are.
fn find_twin(pieces: &[Piece], sentence: &[usize], start: usize, length: usize) -> Option<usize> {
    let run = |from: usize| {
        let words = pieces.get(from..from + length)?;
        let (_, inner) = words.split_last()?;
        (words.iter().all(|p| !p.deleted && p.ordinary())
            && inner.iter().all(|p| p.trail.is_empty()))
        .then_some(words)
    };
    let first = run(start)?;
    let last = &first[length - 1].trail;
    if !last.is_empty() && last != "," {
        return None;
    }
    // A comma alone can join clauses or mark emphasis. Require an unfinished fragment.
    let unfinished = "i we he she they the a an my our your to and but or because if their";
    let contractions = "i'm it's we're they're you're he's she's";
    let subjects = ["i", "we", "you", "he", "she", "it", "they"];
    let mut next = start + length;
    let ending = first[length - 1].core.to_lowercase().replace('’', "'");
    let after = next + length;
    let restart = length > 1
        && (start == 0 || sentence[start - 1] != sentence[start])
        && subjects.contains(&first[0].core.to_lowercase().as_str())
        && sentence.get(after) == Some(&sentence[start]);
    let fragment = unfinished.split_whitespace().any(|s| s == ending)
        || contractions.split_whitespace().any(|s| s == ending);
    let mut marked = last == "," && (fragment || restart);
    while let Some(piece) = pieces.get(next).filter(|p| p.filler || is_long_dash(&p.word)) {
        if piece.ends_sentence() {
            break;
        }
        marked = true;
        next += 1;
    }
    let second = run(next).filter(|_| marked)?;
    let same_sentence = sentence[next..next + length].iter().all(|&s| s == sentence[start]);
    let same_words = first.iter().zip(second).all(|(a, b)| a.core == b.core);
    (same_sentence && same_words).then_some(next)
}

/// A removed filler's full stop moves to the word before it ("ship it, um." -> "ship it.").
fn move_punctuation(pieces: &mut [Piece]) {
    let mut last_kept: Option<usize> = None;
    for index in 0..pieces.len() {
        if !pieces[index].deleted {
            last_kept = Some(index);
            continue;
        }
        let Some(kept) = last_kept.filter(|_| pieces[index].filler) else { continue };
        let carried: String = pieces[index].trail.chars().filter(|c| PAUSE.contains(*c)).collect();
        let kept = &mut pieces[kept];
        let can_end = |c: char| c.is_alphanumeric() || is_apostrophe(c) || c == '%';
        if carried.is_empty() || kept.ends_sentence() || !kept.core.ends_with(can_end) {
            continue;
        }
        if kept.trail.ends_with(',') {
            kept.word.pop();
            kept.trail.pop();
        }
        kept.word += &carried;
        kept.trail += &carried;
    }
    // A comma left at the very end by a removed closing filler goes too.
    if let Some(kept) = last_kept.filter(|&k| k + 1 < pieces.len()) {
        let kept = &mut pieces[kept];
        if kept.trail.ends_with(',') && kept.word.chars().count() > 1 {
            kept.word.pop();
        }
    }
}

fn join(pieces: &[Piece]) -> String {
    let (mut result, mut started) = (String::new(), false);
    let (mut capital, mut sentence_start) = (false, true);
    for piece in pieces {
        if piece.deleted {
            let was_capital = piece.core.chars().next().is_some_and(char::is_uppercase);
            capital |= piece.filler && sentence_start && was_capital;
            continue;
        }
        result += if started { &piece.gap } else { &pieces[0].gap };
        let core = piece.core.as_str();
        let common = CAPITALISABLE.contains(&core) || CAPITALISABLE_ADVERBS.contains(&core);
        let mut letters = piece.word.chars();
        match letters.next() {
            Some(first) if capital && common => {
                result.extend(first.to_uppercase());
                result += letters.as_str();
            }
            _ => result += &piece.word,
        }
        (started, capital) = (true, false);
        sentence_start = has_any(&piece.trail, PAUSE);
    }
    result
}

/// Reads as code, a command, a path or a quotation rather than prose.
pub fn is_technical(text: &str) -> bool {
    technical_text(text, false)
}

fn price_or_time(piece: &str) -> bool {
    let bare = piece.trim_end_matches([',', '.', ':', '!', '?']);
    if bare.eq_ignore_ascii_case("a.m") || bare.eq_ignore_ascii_case("p.m") {
        return true;
    }
    let Some(amount) = bare.strip_prefix(['$', '€', '£', '¥']) else { return false };
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let whole = match amount.split_once('.') {
        Some((whole, cents)) if cents.len() == 2 && digits(cents) => whole,
        Some(_) => return false,
        None => amount,
    };
    let mut groups = whole.split(',');
    groups.next().is_some_and(digits) && groups.all(|g| g.len() == 3 && digits(g))
}

fn technical_text(text: &str, local_rules: bool) -> bool {
    if has_any(
        text,
        "\n\r\u{b}\u{c}\u{85}\u{2028}\u{2029}\t`|&{}[]<>=\\/*#~^_;\"\u{201c}\u{201d}()",
    ) {
        return true;
    }
    let trimmed = text.trim();
    let sentence = trimmed.starts_with(char::is_uppercase)
        && trimmed.ends_with(['.', '!', '?'])
        && text.split_whitespace().count() >= 4;
    text.split_whitespace().any(|word| {
        let literal = local_rules && price_or_time(word);
        !literal && (word.contains('$') || technical_word(word, sentence))
    })
}

fn technical_word(piece: &str, sentence: bool) -> bool {
    let word: Vec<char> = piece.chars().collect();
    let name = |i: usize| word.get(i).is_some_and(|c| c.is_alphanumeric());
    let letter = |i: usize| word.get(i).is_some_and(|c| c.is_alphabetic());
    for (i, &c) in word.iter().enumerate() {
        if c != '\u{2018}' && !is_apostrophe(c) {
            continue;
        }
        let inside = i > 0 && letter(i - 1) && letter(i + 1);
        let possessive = sentence
            && i > 1
            && word[i - 1].eq_ignore_ascii_case(&'s')
            && word[..i].iter().all(|c| c.is_alphabetic())
            && word[i + 1..].iter().all(|c| ",.!?:;".contains(*c));
        if !inside && !possessive {
            return true;
        }
    }
    if !word.iter().any(|c| c.is_alphanumeric()) {
        let pause = word.iter().all(|c| ",.\u{2026}".contains(*c));
        if !pause && piece != "-" && !is_long_dash(piece) {
            return true;
        }
    }
    if (1..word.len()).any(|i| word[i] == '.' && name(i - 1) && name(i + 1)) {
        return true;
    }
    let dots = word.iter().take_while(|&&c| c == '.').count();
    if (1..=2).contains(&dots) && name(dots) {
        return true;
    }
    word[0] == '-' && (letter(1) || word.get(1) == Some(&'-'))
}

fn is_negation(word: &str) -> bool {
    word.split(['\u{2014}', '\u{2013}', '-']).any(|part| {
        let part = part.to_lowercase().replace('\u{2019}', "'");
        let part = part.trim_matches(|c| "'\u{2018}\"\u{201c}\u{201d}[]{}()".contains(c));
        NEGATIONS.contains(&part) || part.ends_with("n't")
    })
}

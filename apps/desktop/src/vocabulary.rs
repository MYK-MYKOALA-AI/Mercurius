//! The user's own words, ported from `Sources/CursusCore/Vocabulary.swift`.
//! `Tests/Shared/cleanup-cases.json` holds both copies to the same results.

use crate::cleanup::is_technical;
use std::collections::{BTreeMap, HashMap, HashSet};

pub const MAX_TERMS: usize = 500;
pub const MAX_TERM_LENGTH: usize = 50;

#[derive(Debug, Clone, Default)]
pub struct Vocabulary {
    replacements: Vec<(String, String)>,
    spellings: HashMap<String, String>,
}

impl Vocabulary {
    pub fn new(terms: &[String], replacements: &BTreeMap<String, String>) -> Self {
        let mut seen = HashSet::new();
        let terms: Vec<&str> = terms
            .iter()
            .map(|t| t.trim())
            .filter(|t| {
                !t.is_empty()
                    && t.chars().count() <= MAX_TERM_LENGTH
                    && seen.insert(t.to_lowercase())
            })
            .take(MAX_TERMS)
            .collect();
        let mut rules: BTreeMap<String, String> = split_words(&terms);
        for (from, to) in replacements {
            rules.insert(from.clone(), to.clone());
        }
        let mut replacements_list: Vec<(String, String)> = rules
            .into_iter()
            .map(|(from, to)| (from.trim().to_string(), to))
            .filter(|(from, _)| !from.is_empty())
            .collect();
        // Longest first, so "super base" wins over "base".
        replacements_list.sort_by_key(|(from, _)| std::cmp::Reverse(from.chars().count()));

        // Mixed-case brands only: "May" and "US" may be ordinary words.
        let explicit: HashSet<String> = replacements.keys().map(|k| k.to_lowercase()).collect();
        let spellings = terms
            .iter()
            .filter(|t| {
                t.chars().skip(1).any(char::is_uppercase)
                    && t.chars().any(char::is_lowercase)
                    && t.chars().all(char::is_alphanumeric)
                    && !explicit.contains(&t.to_lowercase())
            })
            .map(|t| (t.to_lowercase(), t.to_string()))
            .collect();
        Self { replacements: replacements_list, spellings }
    }

    /// Whole-word replacements, never inside backticks or quotation marks.
    pub fn apply(&self, text: &str) -> String {
        let text: Vec<char> = self.spell(text).chars().collect();
        let mut result = String::new();
        let mut cursor = 0;
        for (start, end) in protected_spans(&text) {
            result += &self.replace(&text[cursor..start]);
            result.extend(&text[start..end]);
            cursor = end;
        }
        result + &self.replace(&text[cursor..])
    }

    fn replace(&self, text: &[char]) -> String {
        let mut text = text.to_vec();
        for (from, to) in &self.replacements {
            text = replace_whole_words(&text, from, to);
        }
        text.into_iter().collect()
    }

    fn spell(&self, text: &str) -> String {
        if self.spellings.is_empty() || is_technical(text) {
            return text.to_string();
        }
        let mut result = String::new();
        for piece in text.split_inclusive(char::is_whitespace) {
            let word = piece.trim_end_matches(char::is_whitespace);
            let word = word.trim_end_matches([',', '.', '!', '?', ':', ';']);
            match self.spellings.get(&word.to_lowercase()) {
                Some(spelling) => result += spelling,
                None => result += word,
            }
            result += &piece[word.len()..];
        }
        result
    }
}

/// "FastAPI" is often heard as "fast api", so the split words are a replacement too.
fn split_words(terms: &[&str]) -> BTreeMap<String, String> {
    // Same embedded words as Swift. Ordinary phrases require an explicit replacement.
    let list = include_str!("../../../Sources/CursusCore/OrdinaryWords.txt");
    let ordinary: HashSet<_> = list.lines().skip(1).flat_map(str::split_whitespace).collect();
    let mut out = BTreeMap::new();
    for term in terms.iter().filter(|t| !t.contains(' ')) {
        let chars: Vec<char> = term.chars().collect();
        let mut parts: Vec<String> = vec![String::new()];
        for (i, &c) in chars.iter().enumerate() {
            if i > 0 && c.is_uppercase() {
                let before = chars[i - 1];
                let lower_next = chars.get(i + 1).is_some_and(|n| n.is_lowercase());
                if before.is_lowercase() || (before.is_uppercase() && lower_next) {
                    parts.push(String::new());
                }
            }
            parts.last_mut().unwrap().extend(c.to_lowercase());
        }
        if (2..=4).contains(&parts.len())
            && parts.iter().all(|p| p.chars().count() >= 2)
            && !parts.iter().all(|p| ordinary.contains(p.as_str()))
        {
            out.insert(parts.join(" "), term.to_string());
        }
    }
    out
}

fn find(text: &[char], from: usize, needle: &[char]) -> Option<usize> {
    (from..=text.len().checked_sub(needle.len())?).find(|&i| text[i..].starts_with(needle))
}

/// Backtick code and quoted text stay exactly as spoken. An unclosed mark protects nothing.
fn protected_spans(text: &[char]) -> Vec<(usize, usize)> {
    let mut spans = Vec::new();
    let mut i = 0;
    while i < text.len() {
        let (inside, close) = match text[i] {
            '`' => {
                let fence = text[i..].iter().take_while(|&&c| c == '`').count();
                (i + fence, vec!['`'; fence])
            }
            '"' => (i + 1, vec!['"']),
            '\u{201c}' => (i + 1, vec!['\u{201d}']),
            _ => {
                i += 1;
                continue;
            }
        };
        match find(text, inside, &close) {
            Some(end) => {
                spans.push((i, end + close.len()));
                i = end + close.len();
            }
            None => i = inside,
        }
    }
    spans
}

fn replace_whole_words(text: &[char], from: &str, to: &str) -> Vec<char> {
    let from: Vec<char> = from.chars().collect();
    let apostrophe = |c: char| c == '\'' || c == '\u{2019}';
    let same = |a: char, b: char| {
        a == b || (apostrophe(a) && apostrophe(b)) || a.to_lowercase().eq(b.to_lowercase())
    };
    let opens = |i: usize| {
        i == 0 || text[i - 1].is_whitespace() || [',', '(', '"', '\u{201c}'].contains(&text[i - 1])
    };
    // Trailing prose punctuation, then a space or the end: never inside "superbase.io".
    let closes = |i: usize| {
        let rest = text[i..].iter().find(|c| !",.!?;:)\"\u{201d}".contains(**c));
        rest.is_none_or(|c| c.is_whitespace())
    };
    let mut result = Vec::with_capacity(text.len());
    let mut i = 0;
    while i < text.len() {
        let end = i + from.len();
        if end <= text.len()
            && opens(i)
            && text[i..end].iter().zip(&from).all(|(&a, &b)| same(a, b))
            && closes(end)
        {
            result.extend(to.chars());
            i = end;
        } else {
            result.push(text[i]);
            i += 1;
        }
    }
    result
}

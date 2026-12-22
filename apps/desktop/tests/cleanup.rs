//! Holds this app's cleanup to the same cases as the Mac app's.

use mercurius_desktop::{cleanup::clean, vocabulary::Vocabulary};
use serde::Deserialize;
use std::collections::{BTreeMap, HashMap};

#[derive(Deserialize)]
struct Shared {
    vocabularies: HashMap<String, Words>,
    cases: Vec<Case>,
}
#[derive(Deserialize)]
struct Words {
    terms: Vec<String>,
    replacements: BTreeMap<String, String>,
}
#[derive(Deserialize)]
struct Case {
    vocabulary: String,
    heard: String,
    typed: String,
}

#[test]
fn matches_the_mac_app() {
    let shared: Shared =
        serde_json::from_str(include_str!("../../../Tests/Shared/cleanup-cases.json")).unwrap();
    let words: HashMap<_, _> = shared
        .vocabularies
        .iter()
        .map(|(name, w)| (name.as_str(), Vocabulary::new(&w.terms, &w.replacements)))
        .collect();
    let wrong: Vec<_> = shared
        .cases
        .iter()
        .filter_map(|case| {
            let typed = clean(&case.heard, &words[case.vocabulary.as_str()]);
            (typed != case.typed)
                .then(|| format!("{:?}\n  Mac:  {:?}\n  here: {typed:?}", case.heard, case.typed))
        })
        .collect();
    assert!(shared.cases.len() > 1000);
    assert!(wrong.is_empty(), "{} differ:\n{}", wrong.len(), wrong.join("\n"));
}

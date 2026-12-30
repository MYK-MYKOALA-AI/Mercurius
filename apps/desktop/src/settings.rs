use crate::{chord::Shortcut, models, vocabulary::Vocabulary};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fs, io, path::PathBuf};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Settings {
    pub shortcut: Shortcut,
    pub model: String,
    /// Empty: whatever the system uses.
    pub microphone: String,
    /// Put back what was on the clipboard once the text has been pasted.
    pub restore_clipboard: bool,
    pub words: Vec<String>,
    /// What is heard, and what to type instead.
    pub replacements: BTreeMap<String, String>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            shortcut: Shortcut::default(),
            model: models::ALL[0].id.into(),
            microphone: String::new(),
            restore_clipboard: true,
            words: Vec::new(),
            replacements: BTreeMap::new(),
        }
    }
}

pub fn path() -> PathBuf {
    std::env::var_os("MERCURIUS_SETTINGS").map(PathBuf::from).unwrap_or_else(|| {
        dirs::config_dir().unwrap_or_default().join("mercurius").join("settings.toml")
    })
}

impl Settings {
    /// A missing file means nothing was changed yet. A broken one is an error, not a reset.
    pub fn load() -> Result<Self, String> {
        match fs::read_to_string(path()) {
            Ok(text) => toml::from_str(&text)
                .map_err(|e| format!("Settings can't be read: {}", e.message())),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(format!("Settings can't be read: {e}")),
        }
    }

    pub fn save(&self) -> Result<(), String> {
        self.save_to(&path()).map_err(|e| format!("Settings can't be saved: {e}"))
    }

    fn save_to(&self, path: &std::path::Path) -> io::Result<()> {
        use std::io::Write;

        let text = toml::to_string_pretty(self).map_err(io::Error::other)?;
        let parent = path.parent().unwrap_or(path);
        fs::create_dir_all(parent)?;
        let mut draft = tempfile::NamedTempFile::new_in(parent)?;
        draft.write_all(text.as_bytes())?;
        draft.persist(path).map(|_| ()).map_err(|e| e.error)
    }

    /// Signal a download without writing a potentially stale copy of the settings.
    pub fn downloaded() -> Result<(), String> {
        notify(&path()).map_err(|e| format!("Settings can't be notified: {e}"))
    }

    pub fn vocabulary(&self) -> Vocabulary {
        Vocabulary::new(&self.words, &self.replacements)
    }
}

fn notify(path: &std::path::Path) -> io::Result<()> {
    fs::create_dir_all(path.parent().unwrap_or(path))?;
    let file = fs::File::options().write(true).create(true).truncate(false).open(path)?;
    file.set_modified(std::time::SystemTime::now())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn download_notification_preserves_newer_edits() {
        let folder = tempfile::tempdir().unwrap();
        let file = folder.path().join("settings.toml");
        notify(&file).unwrap();
        let edit = Settings { microphone: "USB".into(), ..Settings::default() };
        edit.save_to(&file).unwrap();
        notify(&file).unwrap();
        let written = fs::read_to_string(file).unwrap();
        assert_eq!(toml::from_str::<Settings>(&written).unwrap(), edit);
        assert_eq!(fs::read_dir(folder.path()).unwrap().count(), 1);
    }

    #[test]
    fn survives_a_round_trip_and_fills_gaps() {
        let mut settings = Settings { microphone: "USB".into(), ..Settings::default() };
        settings.replacements.insert("super base".into(), "Supabase".into());
        let text = toml::to_string_pretty(&settings).unwrap();
        assert_eq!(toml::from_str::<Settings>(&text).unwrap(), settings);
        let partial: Settings = toml::from_str("shortcut = \"right-ctrl\"").unwrap();
        assert_eq!(partial.shortcut, Shortcut::RightCtrl);
        assert!(partial.restore_clipboard);
        assert!(toml::from_str::<Settings>("shortcut = \"f13\"").is_err());
        assert!(toml::from_str::<Settings>("shortcutt = \"ctrl-alt\"").is_err());
    }
}

//! The settings window, a program of its own so the dictation never waits for it. Every
//! change is saved at once; the running app picks it up within a second.

use crate::{
    audio,
    chord::Shortcut,
    models::{self, Model},
    settings::Settings,
};
use eframe::egui;
use std::{
    sync::{Arc, Mutex},
    thread,
};

#[derive(Clone)]
enum Download {
    Running(f32),
    Failed(String),
}
type Downloads = Arc<Mutex<Option<(&'static str, Download)>>>;

struct Window {
    settings: Settings,
    saved: Settings,
    microphones: Vec<String>,
    download: Downloads,
    /// As typed: half a line isn't a word yet.
    words: String,
    replacements: String,
    problem: Option<String>,
}

pub fn open() -> Result<(), String> {
    let settings = Settings::load()?;
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("Mercurius settings")
            .with_inner_size([460.0, 640.0]),
        ..Default::default()
    };
    eframe::run_native("mercurius", options, Box::new(|_| Ok(Box::new(Window::new(settings)))))
        .map_err(|e| format!("The settings window can't be opened: {e}"))
}

impl Window {
    fn new(settings: Settings) -> Self {
        let pairs = settings.replacements.iter().map(|(from, to)| format!("{from} = {to}"));
        Self {
            words: settings.words.join("\n"),
            replacements: pairs.collect::<Vec<_>>().join("\n"),
            microphones: audio::microphones(),
            saved: settings.clone(),
            settings,
            download: Downloads::default(),
            problem: None,
        }
    }

    fn save(&mut self) {
        self.settings.words = lines(&self.words).map(Into::into).collect();
        self.settings.replacements = lines(&self.replacements)
            .filter_map(|line| line.split_once('='))
            .map(|(from, to)| (from.trim().to_string(), to.trim().to_string()))
            .filter(|(from, _)| !from.is_empty())
            .collect();
        self.problem = save_changes(&mut self.saved, &self.settings, Settings::save).err();
    }

    fn models(&mut self, ui: &mut egui::Ui) {
        let download = self.download.lock().unwrap().clone();
        for model in &models::ALL {
            ui.horizontal(|ui| {
                let installed = model.is_installed();
                let chosen = self.settings.model == model.id;
                if ui.radio(chosen, model.name).clicked() {
                    self.settings.model = model.id.into();
                }
                match &download {
                    Some((id, Download::Running(share))) if *id == model.id => {
                        ui.add(egui::ProgressBar::new(*share).show_percentage());
                    }
                    Some((_, Download::Running(_))) if !installed => _ = ui.label("Waiting"),
                    _ if installed => _ = ui.label("Installed"),
                    _ => {
                        let label = format!("Download, {} MB", model.megabytes);
                        if ui.button(label).clicked() {
                            self.fetch(model, ui.ctx().clone());
                        }
                    }
                }
            });
            ui.small(model.about);
        }
        if let Some((_, Download::Failed(why))) = download {
            ui.colored_label(ui.visuals().error_fg_color, why);
        }
    }

    fn fetch(&self, model: &'static Model, ctx: egui::Context) {
        let download = Arc::clone(&self.download);
        *download.lock().unwrap() = Some((model.id, Download::Running(0.0)));
        thread::spawn(move || {
            let result = model.install(|share| {
                *download.lock().unwrap() = Some((model.id, Download::Running(share)));
                ctx.request_repaint();
            });
            // The running app is told by touching the settings it watches.
            let result = result.and_then(|()| Settings::downloaded());
            *download.lock().unwrap() = result.err().map(|why| (model.id, Download::Failed(why)));
            ctx.request_repaint();
        });
    }
}

fn save_changes(
    saved: &mut Settings,
    current: &Settings,
    write: impl FnOnce(&Settings) -> Result<(), String>,
) -> Result<(), String> {
    if current == saved {
        return Ok(());
    }
    write(current)?;
    *saved = current.clone();
    Ok(())
}

#[test]
fn failed_write_retries_the_same_edit() {
    let mut saved = Settings::default();
    let edit = Settings { microphone: "USB".into(), ..Settings::default() };
    assert!(save_changes(&mut saved, &edit, |_| Err("disk full".into())).is_err());
    let mut written = None;
    save_changes(&mut saved, &edit, |value| {
        written = Some(value.clone());
        Ok(())
    })
    .unwrap();
    assert_eq!(written, Some(edit.clone()));
    assert_eq!(saved, edit);
}

fn lines(text: &str) -> impl Iterator<Item = &str> {
    text.lines().map(str::trim).filter(|line| !line.is_empty())
}

impl eframe::App for Window {
    fn ui(&mut self, ui: &mut egui::Ui, _: &mut eframe::Frame) {
        egui::CentralPanel::default().show(ui, |ui| {
            egui::ScrollArea::vertical().show(ui, |ui| {
                ui.heading("Shortcut");
                if std::env::var_os("WAYLAND_DISPLAY").is_some() {
                    ui.label("Set in your desktop's keyboard settings.");
                } else {
                    ui.horizontal(|ui| {
                        for shortcut in Shortcut::ALL {
                            let label = shortcut.label();
                            ui.radio_value(&mut self.settings.shortcut, shortcut, label);
                        }
                    });
                    ui.small("Hold to talk. Add Space to carry on hands-free. Escape cancels.");
                }
                ui.add_space(12.0);

                ui.heading("Speech");
                self.models(ui);
                ui.small("Speech is turned into text on this computer.");
                ui.add_space(12.0);

                ui.heading("Microphone");
                let system = "System default";
                let name = &self.settings.microphone;
                let shown = if name.is_empty() { system } else { name }.to_string();
                egui::ComboBox::from_id_salt("microphone").selected_text(shown).show_ui(ui, |ui| {
                    let chosen = &mut self.settings.microphone;
                    ui.selectable_value(chosen, String::new(), system);
                    for name in &self.microphones {
                        ui.selectable_value(chosen, name.clone(), name);
                    }
                });
                ui.add_space(12.0);

                ui.heading("Clipboard");
                let label = "Put back what was copied before";
                ui.checkbox(&mut self.settings.restore_clipboard, label);
                ui.add_space(12.0);

                ui.heading("Your words");
                ui.label("Names and terms, one per line");
                ui.add(egui::TextEdit::multiline(&mut self.words).desired_rows(4));
                ui.label("Replacements, one per line: heard = typed");
                ui.add(egui::TextEdit::multiline(&mut self.replacements).desired_rows(4));

                if let Some(problem) = &self.problem {
                    ui.colored_label(ui.visuals().error_fg_color, problem);
                }
            });
        });
        let had_problem = self.problem.is_some();
        self.save();
        if had_problem != self.problem.is_some() {
            ui.ctx().request_repaint();
        }
        if self.problem.is_some() {
            ui.ctx().request_repaint_after(std::time::Duration::from_secs(1));
        }
    }
}

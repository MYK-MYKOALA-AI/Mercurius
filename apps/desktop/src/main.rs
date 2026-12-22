// No console window behind the app on Windows.
#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

use mercurius_desktop::{
    app::App,
    control,
    models::{self, Model},
    policy::Status,
    settings::Settings,
    speech::Transcriber,
    tray::{self, Message, Tray},
    window,
};
use std::{process::ExitCode, sync::mpsc::channel};

const HELP: &str = "\
Mercurius: hold Ctrl + Alt, talk, let go.

mercurius                    start, or open Settings if it is running
mercurius settings           open the settings window
mercurius start|stop|toggle  dictate from a key bound elsewhere (Linux)
mercurius cancel             forget what is being said
mercurius models             list speech models
mercurius download MODEL     download one
mercurius transcribe FILE    print the text of a WAV file";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        [] => run(),
        ["settings"] => window::open(),
        ["models"] => {
            for model in &models::ALL {
                let state = if model.is_installed() { "installed" } else { "not installed" };
                println!("{:<16} {state}, {} MB. {}", model.id, model.megabytes, model.about);
            }
            Ok(())
        }
        ["download", id] => download(id),
        ["transcribe", file] => transcribe(file),
        ["help" | "--help" | "-h"] => {
            println!("{HELP}");
            Ok(())
        }
        [name] if control::COMMANDS.iter().any(|(n, _)| *n == name) => control::send(name),
        _ => Err(HELP.into()),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            fail(&why);
            ExitCode::FAILURE
        }
    }
}

#[cfg(not(windows))]
fn fail(why: &str) {
    eprintln!("{why}");
}

/// There is no console to print to when it is started from the Start menu.
#[cfg(windows)]
fn fail(why: &str) {
    use windows::{
        Win32::UI::WindowsAndMessaging::{MB_ICONWARNING, MessageBoxW},
        core::{HSTRING, w},
    };
    // SAFETY: both strings live until the box is closed.
    unsafe { MessageBoxW(None, &HSTRING::from(why), w!("Mercurius"), MB_ICONWARNING) };
}

fn run() -> Result<(), String> {
    // Not every desktop shows tray icons, so starting it again is another way to Settings.
    if control::is_running() {
        return window::open();
    }
    let (messages, inbox) = channel();
    let tray = Tray::new(messages.clone())?;
    let app = App::start(move |status: Status| {
        eprintln!("{}", tray::describe(&status));
        _ = messages.send(Message::Show(status));
    })?;
    // Nothing works without a model, so the first start goes straight to choosing one.
    if models::ALL.iter().all(|m| !m.is_installed()) {
        tray::open_settings();
    }
    tray.run(&inbox, Some(&app));
    Ok(())
}

fn download(id: &str) -> Result<(), String> {
    let model = Model::find(id).ok_or("No such model. See \"mercurius models\".")?;
    let shown = std::cell::Cell::new(0);
    model.install(|share| {
        let tenth = (share * 10.0) as u32;
        if shown.replace(tenth) != tenth {
            eprintln!("{}%", tenth * 10);
        }
    })
}

fn transcribe(file: &str) -> Result<(), String> {
    let audio = sherpa_onnx::Wave::read(file).ok_or("That isn't a WAV file I can read.")?;
    let text = Transcriber::new(&Settings::load()?)
        .transcribe(audio.samples(), audio.sample_rate() as u32)?;
    println!("{text}");
    Ok(())
}

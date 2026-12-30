//! One copy of the app at a time, and "mercurius toggle" from a key bound elsewhere.

use crate::policy::Event;
use std::sync::mpsc::Sender;

pub const COMMANDS: [(&str, Event); 4] = [
    ("start", Event::Start),
    ("stop", Event::Stop),
    ("toggle", Event::Toggle),
    ("cancel", Event::Escape),
];

#[cfg(unix)]
mod imp {
    use super::*;
    use std::{
        fs,
        io::{ErrorKind, Read, Write},
        os::unix::net::{UnixListener, UnixStream},
        path::PathBuf,
        thread,
        time::Duration,
    };

    fn find(name: &str) -> Option<Event> {
        COMMANDS.iter().find(|(n, _)| *n == name).map(|(_, event)| event.clone())
    }

    fn path() -> Result<PathBuf, String> {
        // Private to this user, and gone after signing out.
        let folder = dirs::runtime_dir().ok_or("XDG_RUNTIME_DIR isn't set.")?;
        Ok(folder.join("mercurius.sock"))
    }

    pub fn is_running() -> bool {
        path().is_ok_and(|path| UnixStream::connect(path).is_ok())
    }

    pub fn serve(events: Sender<Event>) -> Result<(), String> {
        let path = path()?;
        let listener = match UnixListener::bind(&path) {
            Err(e) if e.kind() == ErrorKind::AddrInUse => {
                if is_running() {
                    return Err("Mercurius is already running.".into());
                }
                // Left behind by a copy that was stopped.
                fs::remove_file(&path).and_then(|()| UnixListener::bind(&path))
            }
            bound => bound,
        }
        .map_err(|e| format!("Commands can't be received: {e}"))?;
        let answer = move |mut stream: UnixStream| {
            let mut name = String::new();
            stream.set_read_timeout(Some(Duration::from_secs(1)))?;
            (&stream).take(16).read_to_string(&mut name)?;
            if let Some(event) = find(&name) {
                _ = events.send(event);
                stream.write_all(b"ok")?;
            }
            std::io::Result::Ok(())
        };
        thread::Builder::new()
            .name("commands".into())
            .spawn(move || listener.incoming().flatten().for_each(|stream| _ = answer(stream)))
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn send(name: &str) -> Result<(), String> {
        let ask = || {
            let mut stream = UnixStream::connect(path().map_err(std::io::Error::other)?)?;
            stream.write_all(name.as_bytes())?;
            stream.shutdown(std::net::Shutdown::Write)?;
            let mut reply = String::new();
            stream.read_to_string(&mut reply)?;
            if reply == "ok" { Ok(()) } else { Err(std::io::Error::other("no answer")) }
        };
        ask().map_err(|e| format!("Mercurius isn't running: {e}"))
    }
}

#[cfg(windows)]
mod imp {
    use super::*;
    use windows::{
        Win32::{
            Foundation::{CloseHandle, ERROR_ALREADY_EXISTS, GetLastError},
            System::Threading::{CreateMutexW, OpenMutexW, SYNCHRONIZATION_SYNCHRONIZE},
        },
        core::{PCWSTR, w},
    };

    const NAME: PCWSTR = w!("Local\\Mercurius");

    pub fn is_running() -> bool {
        running(NAME)
    }

    fn running(name: PCWSTR) -> bool {
        // SAFETY: the name is a null-terminated string for this call.
        let probe = unsafe { OpenMutexW(SYNCHRONIZATION_SYNCHRONIZE, false, name) };
        let Ok(handle) = probe else { return false };
        // SAFETY: close just this probe, never the running app's handle.
        _ = unsafe { CloseHandle(handle) };
        true
    }

    #[test]
    fn settings_probe_does_not_keep_the_app_running() {
        use windows::core::HSTRING;

        let name = HSTRING::from(format!("Local\\MercuriusTest{}", std::process::id()));
        let marker = PCWSTR(name.as_ptr());
        // SAFETY: name outlives both probes, and we close only the test handle.
        let app = unsafe { CreateMutexW(None, false, marker) }.unwrap();
        assert!(running(marker));
        unsafe { CloseHandle(app) }.unwrap();
        assert!(!running(marker));
    }

    pub fn serve(_: Sender<Event>) -> Result<(), String> {
        // SAFETY: plain calls with a constant name. The handle stays open on purpose, for
        // as long as this copy runs.
        unsafe {
            let handle = CreateMutexW(None, true, NAME).map_err(|e| e.message())?;
            if GetLastError() == ERROR_ALREADY_EXISTS {
                _ = CloseHandle(handle);
                return Err("Mercurius is already running.".into());
            }
        }
        Ok(())
    }

    pub fn send(_: &str) -> Result<(), String> {
        Err("Commands work on Linux only. Use the shortcut or the tray icon.".into())
    }
}

pub use imp::{is_running, send, serve};

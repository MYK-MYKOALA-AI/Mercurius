//! Presses the paste keys on compositors that let programs add a keyboard (Sway, Hyprland,
//! river and others built on wlroots).

use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    os::fd::AsFd,
    thread,
    time::Duration,
};
use wayland_client::{
    Connection, Dispatch, QueueHandle, delegate_noop,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{wl_registry::WlRegistry, wl_seat::WlSeat},
};
use wayland_protocols_misc::zwp_virtual_keyboard_v1::client::{
    zwp_virtual_keyboard_manager_v1::ZwpVirtualKeyboardManagerV1 as Manager,
    zwp_virtual_keyboard_v1::ZwpVirtualKeyboardV1 as Keyboard,
};

/// An ordinary keyboard. Shift and Insert are in the same place on every layout.
const KEYMAP: &str = "xkb_keymap {
    xkb_keycodes { include \"evdev\" };
    xkb_types { include \"complete\" };
    xkb_compat { include \"complete\" };
    xkb_symbols { include \"pc+us\" };
};\0";
const FORMAT_XKB: u32 = 1;
const SHIFT: u32 = 42;
const INSERT: u32 = 110;
const SHIFT_MASK: u32 = 1;
/// The app in front has to see the new keyboard before the first key, and all of the keys
/// before it goes.
const PAUSE: Duration = Duration::from_millis(15);

struct State;
impl Dispatch<WlRegistry, GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &WlRegistry,
        _: wayland_client::protocol::wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}
delegate_noop!(State: ignore WlSeat);
delegate_noop!(State: ignore Manager);
delegate_noop!(State: ignore Keyboard);

fn failed(error: impl std::fmt::Display) -> String {
    format!("The desktop refused the paste: {error}")
}

pub fn supported() -> bool {
    let Ok(connection) = Connection::connect_to_env() else { return false };
    let name = "zwp_virtual_keyboard_manager_v1";
    registry_queue_init::<State>(&connection).is_ok_and(|(globals, _)| {
        globals.contents().with_list(|list| list.iter().any(|global| global.interface == name))
    })
}

pub fn press_paste() -> Result<(), String> {
    let connection = Connection::connect_to_env().map_err(failed)?;
    let (globals, mut queue) = registry_queue_init::<State>(&connection).map_err(failed)?;
    let handle = queue.handle();
    let seat: WlSeat = globals.bind(&handle, 1..=1, ()).map_err(failed)?;
    let manager: Manager = globals.bind(&handle, 1..=1, ()).map_err(failed)?;
    let keyboard = manager.create_virtual_keyboard(&seat, &handle, ());
    let keymap = keymap().map_err(failed)?;
    keyboard.keymap(FORMAT_XKB, keymap.as_fd(), KEYMAP.len() as u32);
    keyboard.modifiers(0, 0, 0, 0);
    queue.roundtrip(&mut State).map_err(failed)?;
    thread::sleep(PAUSE);

    keyboard.key(0, SHIFT, 1);
    keyboard.modifiers(SHIFT_MASK, 0, 0, 0);
    keyboard.key(1, INSERT, 1);
    keyboard.key(2, INSERT, 0);
    keyboard.key(3, SHIFT, 0);
    keyboard.modifiers(0, 0, 0, 0);
    queue.roundtrip(&mut State).map_err(failed)?;
    thread::sleep(PAUSE);
    keyboard.destroy();
    queue.roundtrip(&mut State).map_err(failed)?;
    Ok(())
}

/// The compositor reads it from a file, which has no name any more when it does.
fn keymap() -> io::Result<fs::File> {
    let folder = dirs::runtime_dir().unwrap_or_else(std::env::temp_dir);
    let path = folder.join(format!("mercurius-keymap-{}", std::process::id()));
    let mut file = OpenOptions::new().read(true).write(true).create_new(true).open(&path)?;
    fs::remove_file(&path)?;
    file.write_all(KEYMAP.as_bytes())?;
    Ok(file)
}

"""A plain text window that keeps its contents in a file, for the desktop tests."""
import sys

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gtk  # noqa: E402

path = sys.argv[1]
view = Gtk.TextView()


def save(buffer):
    with open(path, "w") as file:
        file.write(buffer.get_text(*buffer.get_bounds(), True))


view.get_buffer().connect("changed", save)
window = Gtk.Window(title="Test editor")
window.set_default_size(500, 200)
window.connect("destroy", Gtk.main_quit)
window.add(view)
window.show_all()
Gtk.main()

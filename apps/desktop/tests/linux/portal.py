"""Plays the part of a GNOME or KDE desktop for the tests: passes on shortcuts, and presses
the keys it is asked to on the X11 display. Follows the published portal interfaces, but
only a real desktop can show that it behaves the same."""
import subprocess

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

SHORTCUTS = "org.freedesktop.portal.GlobalShortcuts"
REMOTE = "org.freedesktop.portal.RemoteDesktop"
REQUEST = "org.freedesktop.portal.Request"
HOME = "/org/freedesktop/portal/desktop"


class Handle(dbus.service.Object):
    @dbus.service.signal(REQUEST, signature="ua{sv}")
    def Response(self, code, results):
        pass


class Shortcuts(dbus.service.Object):
    handles = {}

    def path(self, kind, sender, token):
        return f"{HOME}/{kind}/{sender[1:].replace('.', '_')}/{token}"

    def respond(self, sender, options, results):
        path = self.path("request", sender, options["handle_token"])
        handle = self.handles.setdefault(path, Handle(self.connection, path))
        GLib.idle_add(lambda: handle.Response(0, dbus.Dictionary(results, signature="sv")))
        return dbus.ObjectPath(path)

    def open(self, sender, options):
        session = self.path("session", sender, options["session_handle_token"])
        return self.respond(sender, options, {"session_handle": session})

    @dbus.service.method(dbus.PROPERTIES_IFACE, "s", "a{sv}")
    def GetAll(self, interface):
        return {"version": dbus.UInt32(1), "AvailableDeviceTypes": dbus.UInt32(7)}

    @dbus.service.method(SHORTCUTS, "a{sv}", "o", sender_keyword="sender")
    def CreateSession(self, options, sender=None):
        return self.open(sender, options)

    @dbus.service.method(SHORTCUTS, "oa(sa{sv})sa{sv}", "o", sender_keyword="sender")
    def BindShortcuts(self, session, shortcuts, parent, options, sender=None):
        for name, about in shortcuts:
            print("bound", name, about["preferred_trigger"], about["description"], flush=True)
        self.shortcuts = session
        given = [
            (name, {"description": about["description"], "trigger_description": "As asked"})
            for name, about in shortcuts
        ]
        return self.respond(sender, options, {"shortcuts": dbus.Array(given, signature="(sa{sv})")})

    @dbus.service.signal(SHORTCUTS, signature="osta{sv}")
    def Activated(self, session, name, time, options):
        pass

    @dbus.service.signal(SHORTCUTS, signature="osta{sv}")
    def Deactivated(self, session, name, time, options):
        pass

    @dbus.service.method("test.Keys", "", "")
    def Restart(self):
        service = "org.freedesktop.portal.Desktop"
        self.connection.release_name(service)
        self.connection.request_name(service)

    @dbus.service.method("test.Keys", "sb", "")
    def Press(self, name, down):
        signal = self.Activated if down else self.Deactivated
        signal(self.shortcuts, name, dbus.UInt64(1), dbus.Dictionary({}, signature="sv"))


class Portal(Shortcuts):
    granted = False

    @dbus.service.method(REMOTE, "a{sv}", "o", sender_keyword="sender")
    def CreateSession(self, options, sender=None):  # the same name on another interface
        return self.open(sender, options)

    @dbus.service.method(REMOTE, "oa{sv}", "o", sender_keyword="sender")
    def SelectDevices(self, session, options, sender=None):
        print("devices", int(options["types"]), "token", options.get("restore_token"), flush=True)
        return self.respond(sender, options, {})

    @dbus.service.method(REMOTE, "osa{sv}", "o", sender_keyword="sender")
    def Start(self, session, parent, options, sender=None):
        self.granted = True
        results = {"devices": dbus.UInt32(1), "restore_token": "remembered"}
        return self.respond(sender, options, results)

    @dbus.service.method(REMOTE, "oa{sv}iu", "")
    def NotifyKeyboardKeysym(self, session, options, keysym, state):
        if not self.granted:
            raise dbus.exceptions.DBusException("Not allowed")
        name = {0xFFE1: "Shift_L", 0xFF63: "Insert"}[int(keysym)]
        subprocess.run(["xdotool", "keydown" if state else "keyup", name], check=True)


dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
name = dbus.service.BusName("org.freedesktop.portal.Desktop", bus)
portal = Portal(bus, HOME)
print("ready", flush=True)
GLib.MainLoop().run()

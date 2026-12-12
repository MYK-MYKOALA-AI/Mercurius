"""Guards for the native wiring. These never request a grant or install a tap."""
import unittest
from pathlib import Path

sources = Path(__file__).resolve().parents[2] / 'Sources' / 'CursusVox'


class InputSafety(unittest.TestCase):
    def test_no_ui_thread_in_the_keyboard_event_path(self):
        keys = (sources / 'GlobalKeys.swift').read_text()
        self.assertNotIn('CFRunLoopAddSource(CFRunLoopGetMain()', keys)
        self.assertNotIn('DispatchQueue.main.sync', keys)
        self.assertNotIn('CGEvent.tapEnable(tap: current, enable: true)', keys)

    def test_settings_does_not_race_the_permission_dialog(self):
        prompts = (sources / 'PermissionPrompts.swift').read_text()
        for name in ['accessibility', 'inputMonitoring']:
            branch = prompts.split(f'case .{name}:')[-1].split('case .')[0].split('\n        }')[0]
            self.assertFalse('openPrivacy(' in branch and 'Request' in branch, name)


if __name__ == '__main__':
    unittest.main()

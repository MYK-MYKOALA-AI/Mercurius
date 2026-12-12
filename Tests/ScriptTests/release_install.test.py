"""Release installer contract; isolated homes, no network, no real signing or launches."""
from pathlib import Path
import hashlib
import plistlib
import subprocess
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]
TEMPLATE = ROOT / 'scripts/install-release.sh.in'
ASSET = 'Mercurius-1.2.3-arm64.zip'
VERSION = '1.2.3'
TEAM = 'TST0000001'


class ReleaseInstall(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / 'empty home'
        self.home.mkdir()
        self.app = self.home / 'Applications/Mercurius.app'
        self.system = self.root / 'System Applications/Mercurius.app'
        self.system.parent.mkdir()
        self.lock = self.app.parent / '.Mercurius-install.lock'
        self.tools = self.root / 'tools'
        self.tools.mkdir()
        self.archive = self.root / ASSET
        self.log = self.root / 'calls'
        self.env = dict(HOME=str(self.home), ZIP=str(self.archive), LOG=str(self.log), SYSTEM_APP=str(self.system))
        self.info = {'CFBundleIdentifier': 'au.com.mykoala.mercurius', 'CFBundleExecutable': 'CursusVox',
                     'CFBundleShortVersionString': VERSION, 'CFBundlePackageType': 'APPL'}
        self.fixture()
        for name, body in {
            'uname': 'echo "${ARCH-arm64}"',
            'sw_vers': 'echo "${OS-26.1}"',
            'id': 'echo 501',
            'curl': 'if [ -n "$INTERRUPT" ]; then kill -TERM "$PPID"; exit 1; fi; '
                    'if [ -n "$SYSTEM_RACE" ]; then mkdir "$SYSTEM_APP"; fi; '
                    'while [ "$1" != -o ]; do shift; done; cp "$ZIP" "$2"; if [ -n "$DAMAGED" ]; then echo bad >> "$2"; fi',
            'mv': 'test -z "$MOVE_FAIL" || exit 1; '
                  'if [ -n "$RACE" ]; then mkdir "$3/Mercurius.app" && echo other > "$3/Mercurius.app/owner"; fi; '
                  'exec /bin/mv "$@"',
            'codesign': 'test -z "$REJECT_SIGNATURE" || exit 1; '
                        'printf "%s" "$*" | grep -Fq "certificate leaf[subject.OU] = \\"${SIGNED_BY-TST0000001}\\""',
            'syspolicy_check': 'echo "Distribution check result"; test -z "$REJECT_POLICY"',
            'file': 'echo "Mach-O 64-bit executable arm64"',
            'spctl': 'test -z "$REJECT_NOTARY" || exit 1; echo "source=Notarized Developer ID" >&2',
        }.items():
            tool = self.tools / name
            tool.write_text('#!/bin/sh\necho "' + name + ' $*" >> "$LOG"\n' + body + '\n')
            tool.chmod(0o700)

    def fixture(self):
        with zipfile.ZipFile(self.archive, 'w') as archive:
            archive.writestr('Mercurius.app/Contents/Info.plist', plistlib.dumps(self.info))
            binary = zipfile.ZipInfo('Mercurius.app/Contents/MacOS/CursusVox')
            binary.external_attr = 0o100755 << 16
            archive.writestr(binary, 'synthetic-only')

    def isolated_template(self):
        # Keep both Applications paths inside the fixture, even on Macs with Mercurius installed.
        body = TEMPLATE.read_text().replace('system_app="/Applications/Mercurius.app"', 'system_app="$SYSTEM_APP"')
        self.assertNotIn('"/Applications/', body)
        return body

    def attempt(self, **overrides):
        digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        body = self.isolated_template().replace('@VERSION@', VERSION).replace('@TEAM@', TEAM).replace('@SHA256@', digest)
        # Only the temporary fixture copy has an injected path. Real installs fix the system PATH.
        self.assertIn('PATH=/usr/bin:/bin:/usr/sbin:/sbin', body)
        body = body.replace('PATH=/usr/bin:/bin:/usr/sbin:/sbin', f'PATH="{self.tools}:/usr/bin:/bin:/usr/sbin:/sbin"')
        return subprocess.run(['/bin/sh'], text=True, input=body, env={**self.env, **overrides},
                              capture_output=True, timeout=10)

    def test_installs_exact_release_without_launch_or_developer_tools(self):
        result = self.attempt()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.app / 'Contents/MacOS/CursusVox').read_text(), 'synthetic-only')
        log = self.log.read_text()
        self.assertIn('https://github.com/MYK-MYKOALA-AI/Mercurius/releases/download/v1.2.3/' + ASSET, log)
        self.assertIn(TEAM, log)
        self.assertIn('syspolicy_check distribution', log)
        self.assertIn('spctl --assess', log)
        self.assertEqual(list(self.app.parent.iterdir()), [self.app])
        for note in ('menu bar', 'Microphone', 'Accessibility', 'Input Monitoring', 'Speech Recognition', 'Speech languages'):
            self.assertIn(note, result.stdout)

    def test_system_copy_or_dangling_link_refused_before_download(self):
        self.system.mkdir()
        self.assertNotEqual(self.attempt().returncode, 0)
        self.assertTrue(self.system.is_dir())
        self.system.rmdir()
        self.system.symlink_to(self.root / 'absent')
        self.assertNotEqual(self.attempt().returncode, 0)
        self.assertTrue(self.system.is_symlink())
        self.assertNotIn('curl ', self.log.read_text())
        self.assertFalse(self.app.exists())

    def test_system_copy_appearing_mid_download_stops_commit(self):
        result = self.attempt(SYSTEM_RACE='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.system.is_dir())
        self.assertEqual(list(self.app.parent.iterdir()), [])
        self.assertNotIn('mv ', self.log.read_text())

    def test_preexisting_lock_never_stolen_after_possible_interruption(self):
        self.lock.mkdir(parents=True)
        previous = self.app.parent / '.Mercurius-install.abcd1234/previous.app'
        previous.mkdir(parents=True)
        for state in ('empty', 'occupied'):
            if state == 'occupied':
                (self.lock / 'other').write_text('untouched')
            result = self.attempt()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('interrupted', result.stderr)
            self.assertIn(self.lock.name, result.stderr)
            self.assertTrue(self.lock.is_dir())
            self.assertTrue(previous.is_dir())
        self.assertEqual((self.lock / 'other').read_text(), 'untouched')
        self.assertNotIn('curl ', self.log.read_text())

    def test_signal_during_download_releases_own_lock_and_allows_retry(self):
        self.assertNotEqual(self.attempt(INTERRUPT='1').returncode, 0)
        self.assertEqual(list(self.app.parent.iterdir()), [])
        self.assertEqual(self.attempt().returncode, 0)
        self.assertTrue(self.app.is_dir())

    def test_existing_copy_and_symlink_are_untouched(self):
        self.app.mkdir(parents=True)
        self.assertNotEqual(self.attempt().returncode, 0)
        self.assertTrue(self.app.is_dir())
        self.app.rmdir()
        self.app.symlink_to(self.root / 'absent')
        self.assertNotEqual(self.attempt().returncode, 0)
        self.assertTrue(self.app.is_symlink())
        self.assertNotIn('curl ', self.log.read_text())

    def test_no_install_on_unsupported_host_or_failed_verification(self):
        for case in [dict(ARCH='x86_64'), dict(OS='15.6'), dict(REJECT_SIGNATURE='1'),
                     dict(REJECT_POLICY='1'), dict(REJECT_NOTARY='1'), dict(DAMAGED='1'), dict(MOVE_FAIL='1')]:
            with self.subTest(case=case):
                result = self.attempt(**case)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                if self.app.parent.exists():
                    self.assertEqual(list(self.app.parent.iterdir()), [])
        self.info['CFBundleIdentifier'] = 'com.example.unrelated'
        self.fixture()
        self.assertNotEqual(self.attempt().returncode, 0)
        self.assertFalse(self.app.exists())

    def test_wrong_team_and_version_are_refused(self):
        wrong_team = self.attempt(SIGNED_BY='TST0000002')
        self.assertNotEqual(wrong_team.returncode, 0)
        self.assertIn('developer signature', wrong_team.stderr)
        self.info['CFBundleShortVersionString'] = '1.2.2'
        self.fixture()
        wrong_version = self.attempt()
        self.assertNotEqual(wrong_version.returncode, 0)
        self.assertIn('version', wrong_version.stderr)
        self.assertEqual(list(self.app.parent.iterdir()), [])

    def test_competing_copy_at_final_move_is_not_replaced_or_nested(self):
        result = self.attempt(RACE='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(self.app.parent.iterdir()), [self.app])
        self.assertEqual(list(self.app.iterdir()), [self.app / 'owner'])
        self.assertEqual((self.app / 'owner').read_text().strip(), 'other')

    def test_renderer_rejects_untrusted_or_traversing_archives(self):
        for unsafe_path in (None, '../outside'):
            if unsafe_path:
                with zipfile.ZipFile(self.archive, 'a') as archive:
                    archive.writestr(unsafe_path, b'not allowed')
            result = subprocess.run(['/usr/bin/python3', '-I', '-B', str(ROOT / 'scripts/make-release-installer.py'),
                                     str(self.archive), TEAM], capture_output=True, text=True, cwd=self.root)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(list(self.root.glob('*.sh')))
            self.assertIn('invalid archive path' if unsafe_path else 'not an approved distribution', result.stderr)

    def test_command_round_trip_refuses_modified_installer(self):
        # Render against a private copy and local system-tool doubles. The pinned
        # command itself runs offline: its only downloader is a file-copy fixture.
        renderer = ROOT / 'scripts/make-release-installer.py'
        path = f'{self.tools}:/usr/bin:/bin:/usr/sbin:/sbin'
        (self.root / TEMPLATE.name).write_text(self.isolated_template().replace(
            'PATH=/usr/bin:/bin:/usr/sbin:/sbin', f'PATH="{path}"'))
        testing = renderer.read_text().replace("'/usr/bin:/bin:/usr/sbin:/sbin'", repr(path))
        testing = testing.replace("'/usr/bin/xcrun'", "'/usr/bin/true'").replace(
            "'zip': str(path)", "'LOG': '/dev/null', 'zip': str(path)")
        local = self.root / renderer.name
        local.write_text(testing)
        result = subprocess.run(['/usr/bin/python3', '-I', '-B', str(local), str(self.archive), TEAM],
                                cwd=self.root, capture_output=True, text=True, check=True)
        setup = self.root / 'install-Mercurius-1.2.3.sh'
        self.assertIn(hashlib.sha256(setup.read_bytes()).hexdigest(), result.stdout)
        self.assertEqual(len(result.stdout.splitlines()), 1)
        self.assertIn('Distribution check result', result.stderr)
        self.assertEqual(result.stdout.count('/usr/bin/curl'), 1)
        # The inspect-first alternative must identify both exact assets, independently of the command.
        self.assertIn('Not published', result.stderr)
        self.assertIn(TEAM, result.stderr)
        for asset in (setup, self.archive):
            self.assertIn('https://github.com/MYK-MYKOALA-AI/Mercurius/releases/download/v1.2.3/' + asset.name,
                          result.stderr)
            self.assertIn(hashlib.sha256(asset.read_bytes()).hexdigest(), result.stderr)
        self.assertNotIn('|', result.stdout)
        helper = self.root / 'copy-script'
        helper.write_text('#!/bin/sh\nwhile [ "$1" != -o ]; do shift; done; cp "$SETUP" "$2"\n')
        helper.chmod(0o700)
        command = result.stdout.strip().replace('/usr/bin/curl', f'"{helper}"')
        env = {**self.env, 'SETUP': str(setup), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}
        good = setup.read_bytes()
        for shell in (['/bin/sh'], ['/bin/zsh', '-f']):
            with self.subTest(shell=shell):
                home = self.root / Path(shell[0]).name
                home.mkdir()
                app = home / 'Applications/Mercurius.app'
                env['HOME'] = str(home)
                setup.write_bytes(b'exit 0\n')
                bad = subprocess.run([*shell, '-c', command], cwd=self.root, env=env, capture_output=True, timeout=10)
                self.assertNotEqual(bad.returncode, 0)
                self.assertIn(b'checksum mismatch', bad.stderr)
                self.assertFalse(app.exists())
                setup.write_bytes(good)
                run = subprocess.run([*shell, '-c', command], cwd=self.root, env=env, capture_output=True, timeout=10)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertTrue(app.exists())


if __name__ == '__main__':
    unittest.main()

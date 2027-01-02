"""Exercise packaging boundaries with fake compiler/signing tools; no app launches."""
from pathlib import Path
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[2]
RESOURCES = ['PrivacyInfo.xcprivacy', 'AppIcon.icns', 'Licences.txt', 'PixelifySans.ttf', 'OFL-PixelifySans.txt', 'Koa/koa-hello-512.png', 'Koa/koa-listen-512.png', 'Koa/koa-happy-512.png', 'Koa/koa-think-512.png']


class BuildBoundary(unittest.TestCase):
    def fixture(self, parent):
        root = parent / 'source'
        (root / 'scripts').mkdir(parents=True)
        shutil.copyfile(REPO / 'scripts/build-app.sh', root / 'scripts/build-app.sh')
        shutil.copyfile(REPO / 'scripts/install.sh', root / 'scripts/install.sh')
        (root / 'Resources/Koa').mkdir(parents=True)
        (root / '.gitignore').write_text('dist/\n')
        (root / 'Package.swift').write_text('// synthetic manifest fixture')
        for name in RESOURCES:
            (root / 'Resources' / name).write_bytes(b'fixture')
        (root / 'Resources/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'au.com.mykoala.mercurius'}))
        shutil.copyfile(REPO / 'Resources/Mercurius.entitlements', root / 'Resources/Mercurius.entitlements')
        tools = parent / 'tools'
        tools.mkdir()
        binary = tools / 'CursusVox'
        binary.write_text('fixture executable')
        for name, text in {
            'uname': '#!/bin/sh\nprintf "%s\\n" "$FIXTURE_ARCH"\n',
            'xcrun': '#!/bin/sh\ncase "$*" in *--show-bin-path*) printf "%s\\n" "$FIXTURE_BIN";; '
                     '*--product*) [ -z "${FIXTURE_SWAP:-}" ] || /usr/bin/plutil -replace CFBundleIdentifier '
                     '-string com.example.other "$HOME/Applications/${FIXTURE_APP:-Mercurius}.app/Contents/Info.plist";; esac\n',
            'plutil': '#!/bin/sh\nexit 0\n',
            'codesign': '#!/bin/sh\nprintf "%s\\n" "$*" >> "$FIXTURE_LOG"\n'
                        'case "$*" in --verify*-install.*) [ -z "${FIXTURE_VERIFY_FAIL:-}" ] || exit 1;; esac\n',
            'mv': '#!/bin/sh\ncase "$1" in */.Mercurius*-install.*/Mercurius*.app) '
                  '[ -z "${FIXTURE_MV_FAIL:-}" ] || exit 1; '
                  '[ -z "${FIXTURE_MV_INTERRUPT:-}" ] || { kill -TERM "$PPID"; sleep 1; exit 1; };; esac\n'
                  'exec /bin/mv "$@"\n',
            'sw_vers': '#!/bin/sh\nprintf "%s\\n" "${FIXTURE_MACOS:-26.1}"\n',
            'security': '#!/bin/sh\nprintf "%s" "$FIXTURE_IDENTITIES"\n',
            'pgrep': '#!/bin/sh\nexit 1\n',
            'open': '#!/bin/sh\nprintf "open %s\\n" "$*" >> "$FIXTURE_LOG"\n',
        }.items():
            path = tools / name
            path.write_text(text)
            path.chmod(0o755)
        env = {'PATH': str(tools) + os.pathsep + os.environ['PATH'], 'HOME': os.environ['HOME'],
               'FIXTURE_BIN': str(tools), 'FIXTURE_ARCH': 'arm64',
               'MERCURIUS_SIGNING_IDENTITY': 'Fixture identity', 'FIXTURE_LOG': str(parent / 'log'),
               'FIXTURE_IDENTITIES': ''}
        return root, env

    def test_icon_export_reports_failed_optional_copy(self):
        with tempfile.TemporaryDirectory() as directory:
            parent = Path(directory)
            root, env = self.fixture(parent)
            shutil.copyfile(REPO / 'scripts/make-icon.sh', root / 'scripts/make-icon.sh')
            for name, command in [('swift', 'printf icon > "$2"'), ('sips', ':'), ('iconutil', ':'), ('python3', ':')]:
                tool = parent / 'tools' / name
                tool.write_text('#!/bin/sh\n' + command + '\n')
                tool.chmod(0o755)
            def export(*args):
                return subprocess.run(['sh', 'scripts/make-icon.sh', *args], cwd=root,
                                      env=env, capture_output=True, text=True)
            self.assertEqual(export().returncode, 0)
            target = parent / 'copy with spaces.png'
            self.assertEqual(export(target).returncode, 0)
            self.assertEqual(target.read_bytes(), b'icon')
            failed = export(parent / 'missing' / 'icon.png')
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn('missing', failed.stderr)

    def test_source_archive_and_git_clone_have_honest_source_stamps(self):
        for mode in ['archive', 'clean-clone', 'untracked-source', 'modified-manifest']:
            cloned = mode != 'archive'
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                parent = Path(directory)
                root, env = self.fixture(parent)
                subprocess.run(['git', 'init', '-q', str(root if cloned else parent)], check=True)
                if cloned:
                    subprocess.run(['git', 'add', '.gitignore', 'scripts', 'Resources', 'Package.swift'], cwd=root, check=True)
                    subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                                    'commit', '-qm', 'fixture'], cwd=root, check=True)
                    if mode == 'untracked-source':
                        (root / 'Sources').mkdir()
                        (root / 'Sources/uncommitted.swift').write_text('// fixture')
                    elif mode == 'modified-manifest':
                        (root / 'Package.swift').write_text('// modified manifest fixture')
                result = subprocess.run(['sh', 'scripts/build-app.sh'], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                app = Path(result.stdout.splitlines()[-1])
                info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
                if mode in ['untracked-source', 'modified-manifest']:
                    self.assertTrue(info['CursusSourceRevision'].endswith('-dirty'))
                elif cloned:
                    expected = subprocess.check_output(['git', 'rev-parse', '--short=12', 'HEAD'], cwd=root, text=True).strip()
                    self.assertEqual(info['CursusSourceRevision'], expected)
                else:
                    self.assertEqual(info['CursusSourceRevision'], 'source-archive')

    def test_invalid_identity_resources_and_host_fail_before_build(self):
        for invalid in ['missing', 'ad-hoc', 'symlink', 'intel']:
            with self.subTest(invalid=invalid), tempfile.TemporaryDirectory() as directory:
                root, env = self.fixture(Path(directory))
                if invalid == 'missing':
                    env.pop('MERCURIUS_SIGNING_IDENTITY')
                elif invalid == 'ad-hoc':
                    env['MERCURIUS_SIGNING_IDENTITY'] = '-'
                elif invalid == 'intel':
                    env['FIXTURE_ARCH'] = 'x86_64'
                else:
                    icon = root / 'Resources/AppIcon.icns'
                    icon.unlink()
                    icon.symlink_to(root / 'Resources/Licences.txt')
                result = subprocess.run(['sh', 'scripts/build-app.sh'], cwd=root, env=env, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                expected = {'missing': b'Set your own Apple', 'ad-hoc': b'ad-hoc signing is not supported',
                            'symlink': b'Missing or symlinked resource: AppIcon.icns',
                            'intel': b'Requires an Apple Silicon Mac.'}
                self.assertIn(expected[invalid], result.stderr)
                self.assertFalse((root / 'dist').exists())

    def test_storage_names_come_only_from_app_identity(self):
        # A hard-coded name would make the Beta share keys, history or recordings with stable.
        shared = re.compile(r'au\.com\.mykoala|(?:Application Support|Library/Logs|Library/Caches)/Mercurius|"Mercurius/')
        found = [f'{path.name}:{number}' for path in sorted((REPO / 'Sources').rglob('*.swift'))
                 if path.name != 'AppIdentity.swift'
                 for number, line in enumerate(path.read_text().splitlines(), 1)
                 if shared.search(line) and 'DispatchQueue(label:' not in line and not line.lstrip().startswith('//')]
        self.assertEqual(found, [])

    def test_beta_builds_and_installs_beside_stable(self):
        with tempfile.TemporaryDirectory() as directory:
            parent = Path(directory)
            root, env = self.fixture(parent)
            home = parent / 'home'
            stable = home / 'Applications/Mercurius.app'
            (stable / 'Contents').mkdir(parents=True)
            (stable / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'au.com.mykoala.mercurius'}))
            before = (stable / 'Contents/Info.plist').read_bytes()
            env.update(HOME=str(home), MERCURIUS_CHANNEL='beta')
            for run in [1, 2]:
                result = subprocess.run(['sh', 'scripts/install.sh'], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
            info = plistlib.loads((home / 'Applications/Mercurius Beta.app/Contents/Info.plist').read_bytes())
            self.assertEqual(info['CFBundleIdentifier'], 'au.com.mykoala.mercurius.beta')
            self.assertEqual((info['CFBundleName'], info['CFBundleDisplayName']), ('Mercurius Beta', 'Mercurius Beta'))
            self.assertEqual((stable / 'Contents/Info.plist').read_bytes(), before)
            self.assertEqual(len(list((home / '.Trash').glob('Mercurius Beta *.app'))), 1)
            env['MERCURIUS_CHANNEL'] = 'nightly'
            for script in ['build-app.sh', 'install.sh']:
                result = subprocess.run(['sh', 'scripts/' + script], cwd=root, env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('stable or beta', result.stderr)

    def test_release_binary_with_self_test_hooks_is_refused(self):
        for flag in [b'--self-test-docs', b'--self-test-keys', b'--self-test-capture',
                     b'--verify-capture', b'--verify-live-preview', b'--verify-permissions', b'--verify-pill-presentation']:
            with self.subTest(flag=flag), tempfile.TemporaryDirectory() as directory:
                root, env = self.fixture(Path(directory))
                (Path(env['FIXTURE_BIN']) / 'CursusVox').write_bytes(b'\xcf\xfa\xed\xfe\x00\xff' + flag + b'\x00\x80')
                result = subprocess.run(['sh', 'scripts/build-app.sh'], cwd=root, env=env, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(b'debug-only self-test hooks', result.stderr)
                log = Path(env['FIXTURE_LOG'])
                self.assertNotIn(b'--sign', log.read_bytes() if log.exists() else b'')

    def test_missing_release_binary_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root, env = self.fixture(Path(directory))
            (Path(env['FIXTURE_BIN']) / 'CursusVox').unlink()
            result = subprocess.run(['sh', 'scripts/build-app.sh'], cwd=root, env=env, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b'Release binary is missing.', result.stderr)

    def test_install_finds_one_own_identity_and_trashes_only_the_old_copy(self):
        dev = 'A' * 40
        one = f'  1) {dev} "Apple Development: Fixture Person (TEAM000001)"\n     1 valid identities found\n'
        two = one + f'  2) {"B" * 40} "Apple Development: Fixture Other (TEAM000002)"\n'
        channels = {'stable': ('Mercurius', 'au.com.mykoala.mercurius'), 'beta': ('Mercurius Beta', 'au.com.mykoala.mercurius.beta')}
        for channel, (name, bundle_id) in channels.items():
          for case in ['one', 'none', 'two', 'explicit', 'old-macos', 'foreign-app', 'symlink', 'verify-fails',
                       'final-move-fails', 'interrupted', 'swapped-during-build', 'locked', 'wrong-built-app']:
              if channel == 'beta' and case == 'wrong-built-app':
                  continue  # The Beta build always writes its own identifier.
              with self.subTest(channel=channel, case=case), tempfile.TemporaryDirectory() as directory:
                  parent = Path(directory)
                  root, env = self.fixture(parent)
                  home = parent / 'home with space'
                  old = home / f'Applications/{name}.app'
                  env.update(MERCURIUS_CHANNEL=channel, FIXTURE_APP=name)
                  (old / 'Contents').mkdir(parents=True)
                  bundle = 'com.example.other' if case == 'foreign-app' else bundle_id
                  (old / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': bundle}))
                  (old / 'old').write_text('previous build')
                  (home / 'Applications/Other.app').mkdir()
                  if case == 'symlink':
                      shutil.rmtree(old)
                      old.symlink_to(home / 'Applications/Other.app')
                  env['HOME'] = str(home)
                  if case != 'explicit':
                      env.pop('MERCURIUS_SIGNING_IDENTITY')
                  env['FIXTURE_IDENTITIES'] = two if case == 'two' else ('' if case == 'none' else one)
                  if case == 'wrong-built-app':
                      (root / 'Resources/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'com.example.other'}))
                  if case == 'old-macos':
                      env['FIXTURE_MACOS'] = '15.6'
                  if case == 'verify-fails':
                      env['FIXTURE_VERIFY_FAIL'] = '1'
                  if case == 'final-move-fails':
                      env['FIXTURE_MV_FAIL'] = '1'
                  if case == 'interrupted':
                      env['FIXTURE_MV_INTERRUPT'] = '1'
                  if case == 'swapped-during-build':
                      env['FIXTURE_SWAP'] = '1'
                  if case == 'locked':
                      (home / f'Applications/.{name}-install.lock').mkdir()
                  result = subprocess.run(['sh', 'scripts/install.sh'], cwd=root, env=env, capture_output=True, text=True)
                  log = (parent / 'log').read_text() if (parent / 'log').exists() else ''
                  leftovers = sorted(p.name for p in (home / 'Applications').glob('.Mercurius*-install*'))
                  self.assertEqual(leftovers, [f'.{name}-install.lock'] if case == 'locked' else [])
                  if case in ['one', 'explicit']:
                      self.assertEqual(result.returncode, 0, result.stderr)
                      self.assertTrue((old / 'Contents/MacOS/CursusVox').is_file())
                      self.assertFalse((old / 'old').exists())
                      trashed = list((home / '.Trash').glob(name + ' 2*.app'))
                      self.assertEqual(len(trashed), 1)
                      self.assertEqual((trashed[0] / 'old').read_text(), 'previous build')
                      self.assertTrue((home / 'Applications/Other.app').is_dir())
                      self.assertIn('--sign ' + (dev if case == 'one' else 'Fixture identity'), log)
                      self.assertIn('open ' + str(old), log)
                      self.assertIn('no API key', result.stdout)
                      self.assertEqual(list((root / 'dist').iterdir()), [])
                  else:
                      self.assertNotEqual(result.returncode, 0)
                      expected = {'none': 'Manage Certificates', 'two': 'more than one Apple Development',
                                  'old-macos': 'macOS 26 or later', 'foreign-app': 'is not a Mercurius build',
                                  'symlink': 'is not a Mercurius build', 'verify-fails': '',
                                  'final-move-fails': 'previous Mercurius is back where it was',
                                  'interrupted': 'previous Mercurius is back where it was',
                                  'swapped-during-build': 'is not a Mercurius build',
                                  'locked': 'Another Mercurius install is running',
                                  'wrong-built-app': 'wrong bundle identifier'}[case]
                      self.assertIn(expected, result.stderr)
                      self.assertFalse((home / '.Trash').exists())
                      self.assertNotIn('open ', log)
                      if case == 'symlink':
                          self.assertTrue(old.is_symlink())
                      else:
                          self.assertEqual((old / 'old').read_text(), 'previous build')
                      if case not in ['verify-fails', 'final-move-fails', 'interrupted', 'swapped-during-build', 'wrong-built-app']:
                          self.assertNotIn('--sign', log)
    def test_install_deletes_only_its_own_build_folder(self):
        for bad in ['outside', 'dotdot', 'other-prefix', 'nested']:
            with self.subTest(bad=bad), tempfile.TemporaryDirectory() as directory:
                parent = Path(directory)
                root, env = self.fixture(parent)
                targets = {'outside': parent / 'victim/Mercurius.app',
                           'dotdot': root / 'dist/Mercurius.x/../../victim/Mercurius.app',
                           'other-prefix': root / 'dist/Keep.x/Mercurius.app',
                           'nested': root / 'dist/Mercurius.x/keep/Mercurius.app'}
                target = targets[bad]
                real = Path(str(target).replace('dist/Mercurius.x/../../', ''))
                (real / 'Contents').mkdir(parents=True)
                (real / 'Contents/keep').write_text('must survive')
                (root / 'dist/Mercurius.x').mkdir(parents=True, exist_ok=True)
                (root / 'scripts/build-app.sh').write_text(f'printf "%s\\n" "{target}"\n')
                env['HOME'] = str(parent / 'home')
                result = subprocess.run(['sh', 'scripts/install.sh'], cwd=root, env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Unexpected build output', result.stderr)
                self.assertEqual((real / 'Contents/keep').read_text(), 'must survive')
                self.assertFalse((parent / 'home/Applications/Mercurius.app').exists())

    def test_install_preserves_a_running_copy_and_unsaved_recovery(self):
        with tempfile.TemporaryDirectory() as directory:
            parent = Path(directory)
            root, env = self.fixture(parent)
            home = parent / 'home with space'
            old = home / 'Applications/Mercurius.app'
            (old / 'Contents/MacOS').mkdir(parents=True)
            (old / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'au.com.mykoala.mercurius'}))
            decoy = parent / 'Other.app/Contents/MacOS'
            decoy.mkdir(parents=True)
            for folder in [old / 'Contents/MacOS', decoy]:
                shutil.copyfile('/bin/sleep', folder / 'CursusVox')
                (folder / 'CursusVox').chmod(0o755)
                # A copied system binary must be re-signed or macOS kills it on launch.
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(folder / 'CursusVox')],
                               check=True, capture_output=True)
            running = subprocess.Popen([str(old / 'Contents/MacOS/CursusVox'), '60'])
            other = subprocess.Popen([str(decoy / 'CursusVox'), '60'])
            try:
                time.sleep(0.5)
                self.assertIsNone(running.poll())
                self.assertIsNone(other.poll())
                env['HOME'] = str(home)
                result = subprocess.run(['sh', 'scripts/install.sh'], cwd=root, env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Save', result.stderr)
                self.assertIsNone(running.poll())
                self.assertIsNone(other.poll())
                self.assertFalse((home / '.Trash').exists())
                self.assertFalse((parent / 'log').exists(), 'check before building')
                running.terminate()
                running.wait(timeout=5)
                retry = subprocess.run(['sh', 'scripts/install.sh'], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(retry.returncode, 0, retry.stderr)
                self.assertIsNone(other.poll())
            finally:
                for process in [running, other]:
                    if process.poll() is None:
                        process.kill()
                        process.wait()

    def test_install_handles_trailing_slash_duplicate_identity_and_failed_copy(self):
        for mode in ['running', 'duplicate', 'failed-copy']:
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                parent = Path(directory)
                root, env = self.fixture(parent)
                home = parent / 'home with space'
                app = home / 'Applications/Mercurius.app'
                (app / 'Contents').mkdir(parents=True)
                bundle = {'CFBundleIdentifier': 'au.com.mykoala.mercurius'}
                (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(bundle))
                env['HOME'] = str(home) + '///'
                env['MERCURIUS_NO_OPEN'] = '1'
                env['FAKE_RUNNING'] = str(app / 'Contents/MacOS/CursusVox') if mode == 'running' else ''
                if mode == 'duplicate':
                    env.pop('MERCURIUS_SIGNING_IDENTITY')
                    identity = 'A' * 40
                    env['FIXTURE_IDENTITIES'] = ''.join(
                        f'  {n}) {identity} "Apple Development: Fixture"\n' for n in (1, 2))
                for tool, command in [('ps', 'echo "$FAKE_RUNNING"'), ('ditto', 'exit 17')]:
                    stub = parent / 'tools' / tool
                    stub.write_text('#!/bin/sh\n' + command + '\n')
                    stub.chmod(0o755)
                result = subprocess.run(['sh', 'scripts/install.sh'], cwd=root, env=env,
                                        capture_output=True, text=True)
                if mode == 'running':
                    self.assertIn('is running', result.stderr)
                    self.assertFalse((parent / 'log').exists())
                else:
                    self.assertEqual(result.returncode, 17, result.stderr)
                self.assertFalse(list((root / 'dist').glob('Mercurius.*')))
                self.assertTrue((app / 'Contents/Info.plist').is_file())

    def test_install_rechecks_before_swap_and_stops_if_process_list_fails(self):
        for mode in ['started-during-build', 'unavailable']:
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                parent = Path(directory)
                root, env = self.fixture(parent)
                home = parent / 'home with space'
                env['HOME'] = str(home)
                old = home / 'Applications/Mercurius.app'
                (old / 'Contents').mkdir(parents=True)
                (old / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'au.com.mykoala.mercurius'}))
                (old / 'original').write_text('keep')
                ps = parent / 'tools/ps'
                ps.write_text('#!/bin/sh\n' + ('exit 1\n' if mode == 'unavailable' else
                              'if [ -f "$FIXTURE_LOG" ]; then echo "$HOME/Applications/Mercurius.app/Contents/MacOS/CursusVox"; fi\n'))
                ps.chmod(0o755)
                result = subprocess.run(['sh', 'scripts/install.sh'], cwd=root, env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Save' if mode == 'started-during-build' else 'could not check', result.stderr)
                self.assertEqual((old / 'original').read_text(), 'keep')
                self.assertFalse((home / '.Trash').exists())
                self.assertFalse(list((home / 'Applications').glob('.Mercurius-install*')))

    def release_fixture(self, parent):
        root, env = self.fixture(parent)
        shutil.copyfile(REPO / 'scripts/release-mac.sh', root / 'scripts/release-mac.sh')
        (root / 'Resources/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'au.com.mykoala.mercurius', 'CFBundleShortVersionString': '1.2.3'}))
        subprocess.run(['git', 'init', '-q', str(root)], check=True)
        subprocess.run(['git', 'add', '.'], cwd=root, check=True)
        subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                        'commit', '-qm', 'fixture'], cwd=root, check=True)
        tools = parent / 'tools'
        for name, text in {
            'xcrun': 'case "$*" in\n'
                     '*--show-bin-path*) printf "%s\\n" "$FIXTURE_BIN";;\n'
                     'strip*) printf "strip %s\\n" "$*" >> "$FIXTURE_LOG";;\n'
                     'notarytool*) printf "%s\\n" "$*" >> "$FIXTURE_LOG"\n'
                     '  case "$3" in *.zip) verdict=$FIXTURE_ZIP;; *) verdict=$FIXTURE_DMG;; esac\n'
                     '  [ "$verdict" != silent ] || exit 1\n'
                     '  printf \'{"id":"fixture-id","status":"%s"}\' "$verdict";;\n'
                     'stapler*) printf "%s\\n" "$*" >> "$FIXTURE_LOG";;\nesac\n',
            'codesign': 'printf "codesign %s\\n" "$*" >> "$FIXTURE_LOG"\n'
                        'case "$*" in *--entitlements\\ -*) printf "%s" "$FIXTURE_RIGHTS";; '
                        '--display*) printf "%s\\n" "$FIXTURE_SIGNATURE" >&2;; esac\n',
            'hdiutil': 'printf "hdiutil %s\\n" "$*" >> "$FIXTURE_LOG"\nfor last; do :; done\n'
                       'printf image > "$last"\n',
            'spctl': 'printf "spctl %s\\n" "$*" >> "$FIXTURE_LOG"\n[ -z "${FIXTURE_GATEKEEPER:-}" ] || exit 3\n',
            'plutil': 'exec /usr/bin/plutil "$@"\n',
        }.items():
            (tools / name).write_text('#!/bin/sh\n' + text)
            (tools / name).chmod(0o755)
        (root / 'Resources/PrivacyInfo.xcprivacy').write_bytes(plistlib.dumps({}))
        subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                        'commit', '-qam', 'privacy'], cwd=root, check=True)
        key = parent / 'fixture-key'
        key.write_text('not a key')
        env['FIXTURE_RIGHTS'] = (REPO / 'Resources/Mercurius.entitlements').read_text()
        env.update(FIXTURE_ZIP='Accepted', FIXTURE_DMG='Accepted', MERCURIUS_NOTARY_KEY=str(key),
                   MERCURIUS_NOTARY_KEY_ID='FIXTUREID', MERCURIUS_NOTARY_ISSUER='fixture-issuer',
                   FIXTURE_SIGNATURE='flags=0x10000(runtime)\nAuthority=Developer ID Application: Fixture')
        return root, env

    def test_release_notarises_the_app_then_the_disk_image(self):
        with tempfile.TemporaryDirectory() as directory:
            root, env = self.release_fixture(Path(directory))
            result = subprocess.run(['sh', 'scripts/release-mac.sh'], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            log = Path(env['FIXTURE_LOG']).read_text()
            order = ['strip strip -S', '--options runtime --entitlements Resources/Mercurius.entitlements --timestamp',
                     'upload.zip --key', 'stapler staple -q', 'Mercurius.app\n', 'hdiutil create', 'codesign --sign Fixture identity --timestamp',
                     'Mercurius-1.2.3.dmg --key', 'stapler staple -q', 'Mercurius-1.2.3.dmg\n', 'codesign --verify --strict', 'stapler validate -q', 'stapler validate -q',
                     'spctl --assess --type execute', 'spctl --assess --type open']
            at = 0
            for step in order:
                self.assertIn(step, log[at:])
                at = log.index(step, at) + len(step)
            built = next((root / 'dist').iterdir())
            self.assertEqual(sorted(p.name for p in built.iterdir()), ['Mercurius-1.2.3.dmg', 'Mercurius.app'])
            self.assertIn('Nothing was published', result.stdout)

    def test_release_stops_before_a_download_that_other_macs_refuse(self):
        cases = {'dirty': 'must match one commit', 'no-key': 'key file is missing', 'development': 'Developer ID Application',
                 'no-runtime': 'hardened runtime', 'app-refused': 'did not accept upload.zip: Invalid',
                 'no-answer': 'did not accept upload.zip: no answer', 'image-refused': 'did not accept Mercurius-1.2.3.dmg: Invalid',
                 'gatekeeper': '', 'extra-right': 'wrong rights', 'private-resource': 'private folder', 'private-path': 'private folder'}
        for case, expected in cases.items():
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                root, env = self.release_fixture(Path(directory))
                if case == 'dirty':
                    (root / 'extra').write_text('uncommitted')
                elif case == 'no-key':
                    Path(env['MERCURIUS_NOTARY_KEY']).unlink()
                elif case == 'development':
                    env['FIXTURE_SIGNATURE'] = 'flags=0x10000(runtime)\nAuthority=Apple Development: Fixture'
                elif case == 'no-runtime':
                    env['FIXTURE_SIGNATURE'] = 'flags=0x0(none)\nAuthority=Developer ID Application: Fixture'
                elif case == 'app-refused':
                    env['FIXTURE_ZIP'] = 'Invalid'
                elif case == 'no-answer':
                    env['FIXTURE_ZIP'] = 'silent'
                elif case == 'image-refused':
                    env['FIXTURE_DMG'] = 'Invalid'
                elif case == 'gatekeeper':
                    env['FIXTURE_GATEKEEPER'] = '1'
                elif case == 'extra-right':
                    env['FIXTURE_RIGHTS'] = env['FIXTURE_RIGHTS'].replace('</dict>', '<key>com.apple.security.get-task-allow</key><true/></dict>')
                elif case == 'private-resource':
                    (root / 'Resources/Licences.txt').write_bytes(b'/Users' + b'/fixture/build')
                    subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                                    'commit', '-qam', 'resource'], cwd=root, check=True)
                elif case == 'private-path':
                    (Path(env['FIXTURE_BIN']) / 'CursusVox').write_bytes(b'\x00/Users' + b'/fixture/build\x00')
                result = subprocess.run(['sh', 'scripts/release-mac.sh'], cwd=root, env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected, result.stderr)
                self.assertNotIn('Built from', result.stdout)
                self.assertEqual(list((root / 'dist').glob('*')), [], 'a refused download must not be left behind')
                log = Path(env['FIXTURE_LOG']).read_text() if Path(env['FIXTURE_LOG']).exists() else ''
                if case in ['dirty', 'no-key', 'development', 'no-runtime', 'extra-right', 'private-resource', 'private-path']:
                    self.assertNotIn('notarytool', log)
                if case == 'gatekeeper':
                    self.assertIn('spctl --assess', log)
                if case in ['app-refused', 'no-answer']:
                    self.assertNotIn('hdiutil', log)

    def test_every_build_is_hardened_and_beta_is_never_released(self):
        with tempfile.TemporaryDirectory() as directory:
            root, env = self.release_fixture(Path(directory))
            subprocess.run(['sh', 'scripts/build-app.sh'], cwd=root, env=env, check=True, capture_output=True)
            log = Path(env['FIXTURE_LOG']).read_text()
            self.assertIn('--options runtime --entitlements Resources/Mercurius.entitlements', log)
            self.assertNotIn('--timestamp', log)
            self.assertNotIn('strip', log)
            for change in [{'MERCURIUS_RELEASE': '1', 'MERCURIUS_CHANNEL': 'beta'}, {'MERCURIUS_RELEASE': 'yes'}]:
                result = subprocess.run(['sh', 'scripts/build-app.sh'], cwd=root, env={**env, **change},
                                        capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertRegex(result.stderr, 'stable channel|must be 0 or 1')


if __name__ == '__main__':
    unittest.main()

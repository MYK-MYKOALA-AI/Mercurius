#!/usr/bin/env python3
"""Maintainer only: turn a final stapled Mac release ZIP into a pinned installer. Never uploads."""
from pathlib import Path
import hashlib
import re
import stat
import subprocess
import sys
import tempfile
import zipfile


def check_entries(archive):
    seen = set()
    expanded = 0
    for item in archive.infolist():
        parts = item.filename.rstrip('/').split('/')
        key = item.filename.rstrip('/').casefold()
        expanded += item.file_size
        kind = stat.S_IFMT(item.external_attr >> 16)
        if (parts[0] != 'Mercurius.app' or any(x in ('', '.', '..') for x in parts)
                or '\\' in item.filename or key in seen or expanded > 512 * 1024**2
                or kind not in (0, stat.S_IFDIR, stat.S_IFREG)):
            raise SystemExit('invalid archive path, entry type or size')
        seen.add(key)


def main():
    if len(sys.argv) != 3:
        raise SystemExit('Usage: make-release-installer.py Mercurius-X.Y.Z-arm64.zip TEAMID')
    asset, team = Path(sys.argv[1]), sys.argv[2]
    match = re.fullmatch(r'Mercurius-([0-9]+\.[0-9]+\.[0-9]+)-arm64\.zip', asset.name)
    if not match or not re.fullmatch('[A-Z0-9]{10}', team):
        raise SystemExit('Expected a versioned Apple Silicon ZIP and 10-character release team ID.')
    if asset.is_symlink() or not asset.is_file() or asset.stat().st_size > 256 * 1024**2:
        raise SystemExit('Expected a regular release ZIP of at most 256 MiB.')
    version = match.group(1)
    template = Path(__file__).with_name('install-release.sh.in').read_text()
    with tempfile.TemporaryDirectory() as work:
        # Validate, hash and extract one private snapshot, not multiple reads of a moving file.
        stage = Path(work)
        path = stage / 'release.zip'
        data = asset.read_bytes()
        path.write_bytes(data)
        digest = hashlib.sha256(data).hexdigest()
        with zipfile.ZipFile(path) as archive:
            check_entries(archive)
        body = template.replace('@VERSION@', version).replace('@TEAM@', team).replace('@SHA256@', digest)
        # Reuse the consumer's verification steps, without downloading or installing anything.
        _, begin, rest = body.partition('# Begin distribution checks\n')
        check, end, _ = rest.partition('# End distribution checks\n')
        if not (begin and end and check.strip()):
            raise SystemExit('Missing distribution checks.')
        try:
            subprocess.run(['/bin/sh', '-eu', '-c', 'fail() { exit 1; }\n' + check,
                            'release-check'], check=True, stdout=sys.stderr, env={
                                'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'stage': work,
                                'zip': str(path), 'team': team, 'version': version, 'sha': digest,
                            })
            subprocess.run(['/usr/bin/xcrun', 'stapler', 'validate', str(stage / 'Mercurius.app')], check=True,
                           stdout=subprocess.DEVNULL)
        except subprocess.CalledProcessError:
            raise SystemExit('not an approved distribution; no installer generated') from None
    name = f'install-Mercurius-{version}.sh'
    with Path(name).open('x') as out:
        out.write(body)
    script_hash = hashlib.sha256(body.encode()).hexdigest()
    release = f'https://github.com/MYK-MYKOALA-AI/Mercurius/releases/download/v{version}'
    url = f'{release}/{name}'
    # Keep review details separate from the single pinned command on stdout.
    print(f'''Not published. Candidate inspection notes for Mercurius {version}, Developer ID team {team}.
Installer: {url}
SHA-256: {script_hash}
Archive: {release}/{asset.name}
SHA-256: {digest}
Save the installer in a new folder and read it as text before running anything.
In that folder, compare /usr/bin/shasum -a 256 {name} with the trusted installer hash.
Check that the script pins the expected version, team and archive hash. Stop on any mismatch.
Only after verification, run /bin/sh {name}. The script checks the ZIP before extraction.''', file=sys.stderr)
    # A release reviewer publishes this single command only after checking both live assets.
    print(
        '(umask 077; d=$(/usr/bin/mktemp -d) && '
        """trap '/bin/rm -f "$d/setup"; /bin/rmdir "$d"' EXIT && """
        "/usr/bin/curl -q --proto '=https' --proto-redir '=https' -fsSL "
        f"""--connect-timeout 15 --max-time 60 --max-filesize 65536 -o "$d/setup" '{url}' && """
        'actual=$(/usr/bin/shasum -a 256 < "$d/setup") && '
        f"""if test "${{actual%% *}}" = '{script_hash}'; then /bin/sh "$d/setup"; """
        """else echo 'Installer checksum mismatch. Nothing was run.' >&2; exit 1; fi; rc=$?; exit "$rc")"""
    )


if __name__ == '__main__':
    main()

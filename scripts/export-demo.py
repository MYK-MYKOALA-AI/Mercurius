#!/usr/bin/env python3
"""Stage only the approved Mac beta replays and static site in a fresh temporary folder."""
import argparse
import hashlib
from pathlib import Path
import shutil
import tempfile

ROOT = Path(__file__).resolve().parents[1]
WEB = ROOT / 'apps/web'
FILES = (
    '404.html', 'robots.txt', 'sitemap.xml', 'styles.css', 'assets/site.js', 'assets/visits.js',
    'assets/mercurius-logo.webp', 'assets/mercury.webp',
    'assets/fonts/InstrumentSans.woff2', 'assets/fonts/OFL-InstrumentSans.txt',
    'assets/fonts/PixelifySans.woff2', 'assets/fonts/OFL-PixelifySans.txt',
)
VIDEOS = {
    'tour.mp4': '8967eff520b045bcc6f89b08acbbceb89d4f44421054571bfc7652633aaff7d0',
    'speed.mp4': 'a4259afc72ae92aad83327ad39c48daaf28a567ee3f970185a6ec574bb25b869',
    'portrait.mp4': '42ccb2056233481f4ad38452c9d7fad5a60fbf3549a9b5cf6ff495b6777857f3',
}
PLAYER = """<figure class="player">
            <video id="film" muted playsinline controls preload="metadata" src="tour.mp4#t=0.3"
              aria-label="Silent feature tour of the Mac beta"></video>
          </figure>"""
CONTROLS = """<div class="tabs" id="replays" role="group" aria-label="Silent Mac beta replays" hidden>
              <button data-clip="tour" aria-pressed="true">Tour · 57s</button>
              <button data-clip="speed" aria-pressed="false">Speed · 16s</button>
              <button data-clip="portrait" aria-pressed="false">Vertical · 57s</button>
            </div>"""


def replace_once(text, marker, replacement):
    if text.count(marker) != 1:
        raise ValueError('Site template has changed')
    return text.replace(marker, replacement)


def export(videos):
    # Verify the exact bytes we write, even if an input changes mid-export.
    clips = {}
    for name, digest in VIDEOS.items():
        path = videos / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f'Missing regular file: {name}')
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f'Unexpected video checksum: {name}')
        clips[name] = data

    html = (WEB / 'index.html').read_text(encoding='utf-8')
    start = html.index('<!-- Demo start -->')
    end = html.index('<!-- Demo end -->', start) + len('<!-- Demo end -->')
    html = html[:start] + PLAYER + html[end:]
    html = replace_once(html, '<!-- Replay controls -->', CONTROLS)
    html = replace_once(html, '▶ See demo', '▶ Watch demo')
    headers = replace_once((WEB / '_headers').read_text(), "default-src 'none';",
                           "default-src 'none'; media-src 'self';")

    # Refuse a TMPDIR inside a checkout, including a linked worktree.
    temp = Path(tempfile.gettempdir()).resolve()
    if any((parent / '.git').exists() for parent in (temp, *temp.parents)):
        raise ValueError('Choose a system temporary folder outside Git')
    destination = Path(tempfile.mkdtemp(prefix='mercurius-demo-', dir=temp))
    try:
        for name in FILES:
            target = destination / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(WEB / name, target)
        (destination / 'index.html').write_text(html, encoding='utf-8')
        (destination / '_headers').write_text(headers, encoding='utf-8')
        for name, data in clips.items():
            (destination / name).write_bytes(data)
        return destination
    except BaseException:
        shutil.rmtree(destination)
        raise


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--videos', type=Path, required=True, help='Directory of approved local MP4 files')
    try:
        print(export(parser.parse_args().videos))
    except (OSError, ValueError) as error:
        parser.error(str(error))

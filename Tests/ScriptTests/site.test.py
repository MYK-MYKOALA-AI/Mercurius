"""Check the static website's privacy promises: the visit counter, its CSP and its cache tags."""
from pathlib import Path
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

WEB = Path(__file__).resolve().parents[2] / 'apps/web'
COUNTER = WEB / 'assets/visits.js'
SITE = 'mercurius.mykoala.com.au'

# Runs visits.js against fake browser globals and prints what it sent and touched as JSON.
HARNESS = r"""
const vm = require('vm');
const [source, scenario] = [process.argv[1], JSON.parse(process.argv[2])];
const sent = [];
const touched = [];
const listeners = {};
class Element { constructor(href) { this.href = href; } closest() { return this.href ? this : null; } }
const guard = (name) => ({ get() { touched.push(name); return undefined; }, set() { touched.push(name); } });
const document = { referrer: scenario.referrer || '', addEventListener: (type, fn) => { listeners[type] = fn; } };
Object.defineProperty(document, 'cookie', guard('document.cookie'));
const window = { doNotTrack: scenario.windowDnt };
const origin = scenario.origin || 'https://' + scenario.host;
const crypto = { getRandomValues: (a) => a.fill(7) };
if (!scenario.noUUID) crypto.randomUUID = () => 'id-' + Math.random();
const context = {
  location: { hostname: scenario.host, origin, pathname: scenario.path || '/', search: scenario.search || '' },
  navigator: { doNotTrack: scenario.dnt, msDoNotTrack: scenario.msDnt, globalPrivacyControl: scenario.gpc },
  document, window, Element, URL, URLSearchParams, JSON, Date, Array, Uint8Array, Object,
  crypto: scenario.noCrypto ? undefined : crypto,
  fetch: scenario.noFetch ? undefined : (url, init) => { sent.push({ url, init: { ...init, body: JSON.parse(init.body) } }); return Promise.resolve(); },
};
for (const name of ['localStorage', 'sessionStorage', 'indexedDB']) Object.defineProperty(context, name, guard(name));
for (const name of ['localStorage', 'sessionStorage', 'indexedDB']) Object.defineProperty(window, name, guard('window.' + name));
vm.runInNewContext(source, context);
for (const href of scenario.clicks || []) listeners.click && listeners.click({ target: new Element(href) });
console.log(JSON.stringify({ sent, touched }));
"""


def run(**scenario):
    result = subprocess.run(['node', '-e', HARNESS, COUNTER.read_text(), json.dumps(scenario)],
                            check=True, capture_output=True, text=True)
    return json.loads(result.stdout)


@unittest.skipUnless(shutil.which('node') or os.environ.get('CI'), 'node is needed to run the visit counter')
class VisitCounter(unittest.TestCase):
    def test_silent_off_the_site_and_when_asked_not_to_track(self):
        for scenario in [dict(host='localhost'), dict(host='example.github.io'), dict(host=SITE + '.evil.test'),
                         dict(host=SITE, origin=f'http://{SITE}:8080'), dict(host=SITE, origin=f'http://{SITE}'),
                         dict(host=SITE, dnt='1'), dict(host=SITE, dnt='yes'), dict(host=SITE, windowDnt='1'),
                         dict(host=SITE, msDnt='1'), dict(host=SITE, gpc=True),
                         dict(host=SITE, noFetch=True), dict(host=SITE, noCrypto=True)]:
            with self.subTest(**scenario):
                result = run(clicks=['https://github.com/x'], **scenario)
                self.assertEqual(result['sent'], [])
                self.assertEqual(result['touched'], [])

    def test_counts_a_visit_without_cookies_storage_or_a_person(self):
        result = run(host=SITE, search='?utm_source=newsletter&email=someone%40example.com',
                     referrer='https://news.example/item?id=7#top')
        self.assertEqual(result['touched'], [])
        self.assertEqual(len(result['sent']), 1)
        request = result['sent'][0]
        self.assertEqual(request['url'], 'https://us.i.posthog.com/i/v0/e/')
        self.assertEqual(request['init']['credentials'], 'omit')
        body = request['init']['body']
        self.assertRegex(body['api_key'], r'^phc_[A-Za-z0-9]+$')
        self.assertEqual(body['event'], '$pageview')
        props = body['properties']
        self.assertIs(props['$process_person_profile'], False)
        self.assertEqual(props['$current_url'], f'https://{SITE}/')
        self.assertEqual((props['$referrer'], props['$referring_domain']), ('other', 'other'))
        self.assertEqual(props['utm_source'], 'newsletter')
        self.assertNotIn('someone', json.dumps(body))
        self.assertEqual(request['init']['referrerPolicy'], 'no-referrer')
        self.assertTrue(request['init']['keepalive'])

    def test_never_sends_what_a_visitor_typed(self):
        result = run(host=SITE, path='/invite/someone@example.com',
                     search='?utm_source=someone%40example.com&utm_medium=email&utm_campaign=Jane.Doe'
                            '&utm_content=someone%40example.com&utm_term=secret')
        body = result['sent'][0]['init']['body']
        for private in ['someone', 'Jane', 'secret']:
            self.assertNotIn(private, json.dumps(body))
        self.assertEqual(body['properties']['$pathname'], '/other')
        self.assertEqual(body['properties']['$current_url'], f'https://{SITE}/other')
        self.assertEqual(body['properties']['utm_source'], 'other')
        self.assertEqual(body['properties']['utm_medium'], 'email')
        for name in ['utm_campaign', 'utm_content', 'utm_term']:
            self.assertNotIn(name, body['properties'])

    def test_campaign_tags_are_known_labels_or_other(self):
        for source, medium, expected in [('LinkedIn', 'Social', ('linkedin', 'social')),
                                         ('Jane.Doe', 'customer-12345', ('other', 'other')),
                                         ('0400000000', 'email', ('other', 'email'))]:
            with self.subTest(source=source):
                props = run(host=SITE, search=f'?utm_source={source}&utm_medium={medium}&utm_campaign=Jane.Doe'
                            )['sent'][0]['init']['body']['properties']
                self.assertEqual((props['utm_source'], props['utm_medium']), expected)
                self.assertNotIn('utm_campaign', props)

    def test_only_known_referring_sites_are_named(self):
        for referrer, expected in [('https://www.google.com.au/', 'google'), ('https://www.linkedin.com/feed/', 'linkedin.com'),
                                   ('https://t.co/abc', 't.co'), ('https://jane-doe.portal.example/inbox', 'other'),
                                   ('https://customer-12345.example.com/', 'other'), ('https://google.evil.example/', 'other')]:
            with self.subTest(referrer=referrer):
                props = run(host=SITE, referrer=referrer)['sent'][0]['init']['body']['properties']
                self.assertEqual((props['$referrer'], props['$referring_domain']), (expected, expected))

    def test_only_website_referrers_count(self):
        for referrer in ['android-app://com.example.mail/', 'chrome-extension://abcdefghijklmnop/popup.html',
                         'file:///tmp/page.html', 'about:blank', 'not a url']:
            with self.subTest(referrer=referrer):
                props = run(host=SITE, referrer=referrer)['sent'][0]['init']['body']['properties']
                self.assertEqual((props['$referrer'], props['$referring_domain']), ('$direct', '$direct'))

    def test_falls_back_when_random_uuid_is_missing(self):
        result = run(host=SITE, noUUID=True)
        self.assertEqual(len(result['sent']), 1)
        self.assertRegex(result['sent'][0]['init']['body']['distinct_id'], r'^[0-9a-f]{32}$')

    def test_clone_links_point_at_the_project_repository(self):
        repo = Path(__file__).resolve().parents[2]
        for name in ['README.md', 'apps/web/index.html']:
            text = (repo / name).read_text()
            links = re.findall(r'https://github\.com/[^/\s"<]+/Mercurius', text)
            with self.subTest(file=name):
                self.assertTrue(links)
                self.assertEqual(set(links), {'https://github.com/MYK-MYKOALA-AI/Mercurius'})

    def test_counts_only_links_that_leave_the_site(self):
        result = run(host=SITE, clicks=[f'https://{SITE}/#install', 'mailto:a@example.com',
                                        'https://github.com/MYK-MYKOALA-AI/Mercurius?tab=readme'])
        events = [request['init']['body'] for request in result['sent']]
        self.assertEqual([event['event'] for event in events], ['$pageview', 'outbound_link_clicked'])
        self.assertEqual(events[1]['properties']['link_host'], 'github.com')
        self.assertNotIn('link_path', events[1]['properties'])
        self.assertNotIn('MYK-MYKOALA-AI', json.dumps(events[1]))
        self.assertEqual(events[0]['distinct_id'], events[1]['distinct_id'])


class SitePages(unittest.TestCase):
    def test_macos_setup_and_optional_service_disclosures(self):
        root = WEB.parents[1]
        for path in (root / 'README.md', WEB / 'index.html'):
            with self.subTest(file=path.name):
                text = ' '.join(path.read_text().split())
                for label in ('Speech Recognition', 'Input Monitoring', 'Accessibility',
                              'Apple Development', 'Developer ID Application', 'sh scripts/install.sh'):
                    self.assertIn(label, text)
        for path in (root / 'README.md', root / 'SECURITY.md'):
            with self.subTest(file=path.name):
                for disclosure in ('Google', 'YouTube', 'Settings → Online clips', 'Not now', 'seven days'):
                    self.assertIn(disclosure, path.read_text())
        html = ' '.join((WEB / 'index.html').read_text().split())
        self.assertNotIn('noindex', html.lower())
        self.assertIn('noindex', (WEB / '404.html').read_text().lower())
        archive = 'https://github.com/MYK-MYKOALA-AI/Mercurius/archive/refs/heads/main.zip'
        self.assertEqual(html.count(archive), 3)
        self.assertIn(archive, (root / 'README.md').read_text())
        for page in [html, (root / 'README.md').read_text(), (root / 'apps/desktop/README.md').read_text()]:
            self.assertNotRegex(page.lower(), r'private (?:preview|source zip|build)|does not yet ship')
        for disclosure in ('Upgrading from an older Mac build?', 'Keychain', 'on-device rules',
                           'Settings → Online clips', 'Not now', 'seven days'):
            self.assertIn(disclosure, html)

    def test_csp_allows_only_self_hosted_scripts_and_posthog(self):
        headers = (WEB / '_headers').read_text()
        csp = re.search(r'Content-Security-Policy: (.+)', headers).group(1)
        directives = dict(part.strip().split(' ', 1) for part in csp.split(';') if part.strip())
        self.assertEqual(directives['default-src'], "'none'")
        self.assertEqual(directives['frame-ancestors'], "'none'")
        self.assertEqual(directives['script-src'], "'self'")
        self.assertEqual(directives['connect-src'], 'https://us.i.posthog.com/i/v0/e/')
        self.assertNotIn('unsafe', csp)
        self.assertNotIn('media-src', directives)
        for kind in ('style', 'font', 'img'):
            self.assertEqual(directives[kind + '-src'], "'self'")

    def test_every_page_loads_only_hashed_self_hosted_files(self):
        expected = {
            'index.html': ['assets/site.js', 'assets/visits.js', 'styles.css'],
            '404.html': ['styles.css'],
        }
        self.assertEqual(sorted(p.relative_to(WEB).as_posix() for p in WEB.rglob('*.html')), sorted(expected))
        for page, files in expected.items():
            html = (WEB / page).read_text()
            with self.subTest(page=page):
                self.assertNotRegex(html, r'(?i)<style\b|\s(?:style|on\w+)=|data:|javascript:')
                for tag in re.findall(r'<script\b[^>]*>', html):
                    self.assertRegex(tag, r'^<script src="assets/(?:site|visits)\.js\?v=[0-9a-f]{8}" defer>$')
                assets = re.findall(r'(?:href|src)="([^"]+)"', html)
                loaded = []
                for url in assets:
                    if url.startswith(('#', 'https://')) or url == '/':
                        continue
                    if page == '404.html':
                        self.assertTrue(url.startswith('/'))
                    name, _, version = url.lstrip('/').partition('?v=')
                    self.assertEqual(hashlib.sha256((WEB / name).read_bytes()).hexdigest()[:8], version, name)
                    if name.endswith(('.css', '.js')):
                        loaded.append(name)
                self.assertEqual(sorted(loaded), files)
                self.assertNotRegex(html, r'(?:src|href)="(?:https?:)?//[^"]*\.(?:js|css)')
        css = (WEB / 'styles.css').read_text()
        for font in ('InstrumentSans', 'PixelifySans'):
            name = 'assets/fonts/' + font + '.woff2'
            self.assertIn(name + '?v=' + hashlib.sha256((WEB / name).read_bytes()).hexdigest()[:8], css)
            self.assertIn('SIL OPEN FONT LICENSE', (WEB / 'assets/fonts' / ('OFL-' + font + '.txt')).read_text())

    def test_static_page_has_all_install_paths_and_a_worked_example(self):
        html = (WEB / 'index.html').read_text()
        self.assertNotRegex(html, r'<video|\.mp4|<noscript>')
        self.assertIn('Which day should Mercury deliver?', html)
        self.assertFalse(list(WEB.rglob('*.mp4')))
        self.assertIn('Can we book a meeting for Wednesday this week?', html)
        self.assertIn('libpulse-dev', html)
        for command in ('sh scripts/install.sh', 'py -3 apps/desktop/scripts/install.py',
                        'python3 apps/desktop/scripts/install.py', 'py -3 install.py', 'python3 install.py'):
            self.assertIn('>' + command + '</code>', html)
        ids = re.findall(r'\bid="([^"]+)"', html)
        self.assertEqual(len(ids), len(set(ids)))
        for anchor in re.findall(r'href="#([^"]+)"', html):
            self.assertIn(anchor, ids)

    def test_install_default_is_local_and_manually_overridable(self):
        script = (WEB / 'assets/site.js').read_text()
        # Exercise the real setup against a minimal browser, without system clipboard access.
        probe = """
const vm = require('node:vm');
const source = require('node:fs').readFileSync(0, 'utf8');
function check(platform, mobile = false) {
  const item = (dataset) => ({dataset, setAttribute(k, v) { this[k] = v; },
      addEventListener(k, v) { this[k] = v; }});
  const systems = ['mac', 'windows', 'linux'].map(os => item({os}));
  const modes = ['src', 'pkg'].map(mode => item({mode}));
  const nodes = {'[data-os]': systems, '[data-mode]': modes, '[data-install]': []};
  const context = {
    navigator: {platform, userAgentData: {platform, mobile}},
    document: {getElementById: () => ({}), querySelectorAll: s => nodes[s], querySelector: () => ({})}
  };
  vm.runInNewContext(source.split('setupQuest();')[0], context);
  const active = () => systems.find(s => s['aria-pressed'] === 'true')?.dataset.os;
  const initial = active();
  systems[1].click();
  modes[1].click();
  if (active() !== 'windows' || modes[1]['aria-pressed'] !== 'true') throw Error('switch failed');
  return initial;
}
console.log(JSON.stringify([check('Win32'), check('Windows'), check('Linux x86_64'),
  check('Linux'), check('MacIntel'), check('Android', true), check('')]));
"""
        result = subprocess.run(['node', '-e', probe], input=script, text=True,
                                capture_output=True, check=True)
        self.assertEqual(json.loads(result.stdout),
                         ['windows', 'windows', 'linux', 'linux', 'mac', 'mac', 'mac'])

    def test_readme_artwork_and_install_links(self):
        root = WEB.parents[1]
        readme = (root / 'README.md').read_text()
        for os_name in ('mac', 'windows', 'linux'):
            self.assertIn(f'href="#{os_name}"', readme)
            self.assertIn(f'### {os_name.title()}\n', readme)
            self.assertIn(f'assets/go-{os_name}.png', readme)
        self.assertIn('assets/mercurius-sky.png', readme)
        for src, alt in re.findall(r'<img src="([^"]+)"[^>]+alt="([^"]*)"', readme):
            self.assertTrue(alt and (root / src).is_file(), src)

    def test_readme_relative_links(self):
        root = WEB.parents[1]
        readme = (root / 'README.md').read_text()
        for link in re.findall(r'\]\(([^)]+)\)', readme):
            if link.startswith('https://'):
                continue
            file, _, anchor = link.partition('#')
            target = root / (file or 'README.md')
            self.assertTrue(target.is_file(), link)
            if anchor:
                headings = re.findall(r'^#+ (.+)$', target.read_text(), re.MULTILINE)
                slugs = [re.sub(r'[^\w -]', '', title.lower()).replace(' ', '-') for title in headings]
                self.assertIn(anchor, slugs, link)

    def test_export_includes_search_metadata(self):
        from runpy import run_path
        export = run_path(str(WEB.parents[1] / 'scripts/export-demo.py'))
        self.assertTrue({'sitemap.xml', 'robots.txt'}.issubset(export['FILES']))
        self.assertIn('Sitemap: https://mercurius.mykoala.com.au/sitemap.xml', (WEB / 'robots.txt').read_text())
        self.assertIn('<loc>https://mercurius.mykoala.com.au/</loc>', (WEB / 'sitemap.xml').read_text())

    def test_demo_export_refuses_missing_and_unapproved_media(self):
        script = WEB.parents[1] / 'scripts/export-demo.py'
        with tempfile.TemporaryDirectory() as tmp:
            for error in ('Missing', 'Unexpected'):
                result = subprocess.run([sys.executable, script, '--videos', tmp],
                                        capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
                self.assertEqual(result.stdout, '')
                for clip in ('tour', 'speed', 'portrait'):
                    (Path(tmp) / (clip + '.mp4')).write_bytes(b'invalid video')

    def test_only_pages_that_say_so_count_visits(self):
        for path in WEB.glob('**/*.html'):
            html = path.read_text()
            with self.subTest(page=path.name):
                if 'visits.js' in html:
                    self.assertIn('counts visits and clicks on links to other sites with PostHog', html)
        self.assertNotIn('visits.js', (WEB / '404.html').read_text())

    def test_the_page_says_it_counts_visits(self):
        html = (WEB / 'index.html').read_text()
        self.assertIn('This page counts visits and clicks on links to other sites with PostHog', html)


if __name__ == '__main__':
    unittest.main()

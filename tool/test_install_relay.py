"""Offline installer smoke tests. No network, installation or payload execution."""
import base64
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

INSTALLER = Path(__file__).with_name('install_relay.sh')
INDEX = 'https://api.github.com/repos/glitch-228/conest/releases?per_page=20&page='
ROOT = 'https://github.com/glitch-228/conest/releases/'
TAG = 'v0.4.3-nightly.20261218.1'
BASE = ROOT + 'download/' + TAG
MANIFEST = 'RELEASE-MANIFEST.json'
SIGNATURE = 'RELEASE-MANIFEST.ed25519.sig'
RELAY = 'conest_relay-linux-x64-' + TAG
SUPERVISOR = 'conest_relay_supervisor-linux-x64-' + TAG
HIDDEN = 'never-log-this-location'


def mock_fetch():
    """Stand in for either client and record only the fixture's request."""
    root = Path(__file__).parent
    curl = Path(sys.argv[0]).name == 'curl'
    args = sys.argv[1:]
    log = root / 'requests'
    n = len(log.read_text().splitlines()) if log.exists() else 0
    with log.open('a') as out:
        print(args[-1], file=out)
    reply = json.loads((root / 'responses').read_text())[n]
    status = reply.get('status', 200)
    headers = []
    if status:
        headers = ['HTTP/1.1 302 Found', f'Location: https://example.invalid/{HIDDEN}',
                   'Link: <ignored>; rel="next"', '', f'HTTP/2 {status}']
        if reply.get('more'):
            headers.append(f'Link: <https://example.invalid/{HIDDEN}>; rel="next"')
        if 'retry' in reply:
            headers.append(f"Retry-After: {reply['retry']}")
        if reply.get('limited'):
            headers.append('X-RateLimit-Remaining: 0')
    if curl:
        Path(args[args.index('-D') + 1]).write_text('\r\n'.join(headers) + '\r\n')
    else:
        for header in headers:
            print('  ' + header, file=sys.stderr)
    print(HIDDEN, file=sys.stderr)
    file = Path(args[args.index('-o' if curl else '-O') + 1])
    file.write_bytes((root / reply['body']).read_bytes() if 'body' in reply else b'partial')
    return reply.get('exit', 0 if status == 200 else (22 if curl else 8))


def openssl(*args, data=None):
    return subprocess.run(['openssl', *args], input=data, capture_output=True,
                          check=True, timeout=5).stdout


class RelayFetch(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='relay fixtures ')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.tmp = self.root / 'tmp'
        self.tmp.mkdir()
        # Isolate PATH even if detection of the requested client regresses.
        for tool in ('awk', 'base64', 'chmod', 'cp', 'cut', 'grep', 'head',
                     'mktemp', 'mv', 'openssl', 'rm', 'sed', 'sha256sum', 'tr'):
            (self.root / tool).symlink_to(shutil.which(tool))
        self.executable('uname', '#!/bin/sh\nif [ "$1" = -s ]; then echo Linux; else echo x86_64; fi\n')
        self.executable('sleep', '#!/bin/sh\necho "$1" >> "$TMPDIR/delays"\n')
        # Exercise the actual installer only through its verification phase.
        # Neither the fallback supervisor nor any installation code is included.
        prefix, marker, _ = INSTALLER.read_text().partition('if [ "$SIGNATURE_CHECKED" -eq 0 ]; then')
        self.assertTrue(marker)
        (self.root / 'installer').write_text(prefix + '\n[ "$SIGNATURE_CHECKED" -eq 1 ]\n')

        def listing(name, urls):
            (self.root / name).write_text(json.dumps([
                {'assets': [{'browser_download_url': url}]} for url in urls
            ], indent=2))

        listing('canaries', [
            ROOT + f'download/v0.4.3-canary.20261220.{i}/CANARY-MANIFEST.json'
            for i in range(1, 21)
        ])
        listing('release', [BASE + '/' + MANIFEST, BASE + '.older/' + MANIFEST])
        assets = []
        for name in (RELAY, SUPERVISOR):
            body = ('inert fixture ' + name).encode()
            (self.root / name).write_bytes(body)
            assets.append(dict(name=name, sha256=hashlib.sha256(body).hexdigest()))
        manifest = self.root / MANIFEST
        manifest.write_text(json.dumps(dict(tagName=TAG, channel='nightly', assets=assets), indent=2))
        # One-use test material stays in memory. Only the public part and
        # signature reach the installer.
        key = openssl('genpkey', '-algorithm', 'ED25519')
        public = openssl('pkey', '-pubout', '-outform', 'DER', data=key)
        self.key = base64.b64encode(public[-32:]).decode()
        signature = openssl('pkeyutl', '-sign', '-inkey', '/dev/stdin', '-rawin',
                            '-in', manifest, data=key)
        (self.root / SIGNATURE).write_bytes(base64.b64encode(signature))
        self.replies = [dict(body=name) for name in ('release', MANIFEST, SIGNATURE, RELAY, SUPERVISOR)]

    def executable(self, name, source):
        path = self.root / name
        path.write_text(source)
        path.chmod(0o700)

    def simulate(self, replies, *, client='curl', channel='nightly', key=None, tag=None, error=None):
        for file in ('requests', 'curl', 'wget', 'tmp/delays'):
            (self.root / file).unlink(missing_ok=True)
        self.executable(client, f'#!{sys.executable}\n' + Path(__file__).read_text())
        (self.root / 'responses').write_text(json.dumps(replies))
        args = [shutil.which('sh'), self.root / 'installer', '--yes', '--channel', channel]
        if key != '':
            args += ['--release-key', key or self.key]
        if tag:
            args += ['--tag', tag]
        result = subprocess.run(args, env=dict(PATH=str(self.root), TMPDIR=str(self.tmp)),
                                timeout=10, capture_output=True, text=True)
        output = result.stdout + result.stderr
        self.assertNotIn(HIDDEN, output)
        self.assertNotIn('https://', output)
        self.assertFalse(any(item.is_dir() for item in self.tmp.iterdir()))
        if error is None:
            self.assertEqual(result.returncode, 0, output)
            self.assertIn('Release manifest signature: valid.', output)
        else:
            self.assertNotEqual(result.returncode, 0, output)
            self.assertIn(error, output)
        calls = self.root / 'requests'
        return calls.read_text().splitlines() if calls.exists() else []

    def test_find_first_nightly_past_full_canary_page_on_both_clients(self):
        for client in ('curl', 'wget'):
            with self.subTest(client=client):
                calls = self.simulate([dict(body='canaries', more=True)] + self.replies,
                                      client=client)
                self.assertEqual(calls, [INDEX + '1', INDEX + '2'] + [
                    BASE + '/' + name for name in (MANIFEST, SIGNATURE, RELAY, SUPERVISOR)
                ])

    def test_no_next_page_or_repeating_link_stops(self):
        for count in (1, 5):
            replies = [dict(body='canaries', more=count > 1)] * count
            calls = self.simulate(replies, error=f'no nightly release found through release index page {count}')
            self.assertEqual(len(calls), count)
        calls = self.simulate([dict(body='canaries', more=True, limited=True)],
                              error='rate limit exhausted')
        self.assertEqual(calls, [INDEX + '1'])

    def test_forbidden_reports_exact_stage_without_retry_or_redirect(self):
        stages = ['nightly release index page 1', 'release manifest', 'manifest signature',
                  'relay payload', 'supervisor payload']
        for n, stage in enumerate(stages):
            with self.subTest(stage=stage):
                calls = self.simulate(self.replies[:n] + [dict(status=403)],
                                      error=stage + ' failed (HTTP 403')
                self.assertEqual(len(calls), n + 1)
        for response, text in [
            (dict(status=403, limited=True), 'rate limit exhausted'),
            (dict(status=429, retry='1'), 'HTTP 429'),
            (dict(status=503, retry='120'), 'retry deferred by server'),
            (dict(status=503, retry='Wed, 01 Jan 2031 00:00:00 GMT'), 'retry deferred by server'),
            (dict(status=0, exit=5), 'wget exit 5'),
        ]:
            with self.subTest(response=response):
                self.assertEqual(self.simulate([response], client='wget', error=text), [INDEX + '1'])

    def test_bounded_transient_retries_discard_partial_files(self):
        for client in ('curl', 'wget'):
            calls = self.simulate([dict(status=503, retry='3')] * 3, client=client,
                                  error='attempt 3')
            self.assertEqual(calls, [INDEX + '1'] * 3)
            self.assertEqual((self.tmp / 'delays').read_text().split(), ['3', '3'])
        replies = self.replies[:-1] + [dict(status=200, exit=18), dict(status=502), self.replies[-1]]
        calls = self.simulate(replies)
        self.assertEqual(calls[-3:], [BASE + '/' + SUPERVISOR] * 3)
        self.assertEqual((self.tmp / 'delays').read_text().split(), ['1', '2'])

    def test_key_channel_signature_and_hash_are_still_required(self):
        self.assertEqual(self.simulate([], key='', error='no release key'), [])
        self.assertEqual(self.simulate([], channel='canary', error='channel must be'), [])
        self.assertEqual(len(self.simulate(self.replies, key=base64.b64encode(bytes(32)).decode(),
                                           error='signature does not match')), 3)
        self.assertEqual(len(self.simulate(self.replies[:3] + [dict(body=SUPERVISOR)],
                                           error='does not match the release manifest')), 4)

    def test_stable_and_explicit_tag_bypass_only_the_index(self):
        calls = self.simulate([dict(status=403)], channel='stable', error='release manifest failed')
        self.assertEqual(calls, [ROOT + 'latest/download/' + MANIFEST])
        self.assertEqual(self.simulate(self.replies[1:], tag=TAG)[0], BASE + '/' + MANIFEST)


if __name__ == '__main__':
    if Path(sys.argv[0]).name in ('curl', 'wget'):
        raise SystemExit(mock_fetch())
    unittest.main()

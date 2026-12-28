"""Exercise bridge staging offline with tiny git and Go stand-ins."""

import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / 'tool/build_lyrebird.sh'
COMMIT = re.search(r'^COMMIT=(\w+)$', BUILD.read_text(), re.M)[1]
NDK = re.search(r'^\s*ndk_version=([0-9.]+)$', BUILD.read_text(), re.M)[1]


class BridgeBuildTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.cache = self.root / 'bridge cache'
        self.out = self.root / 'stage dir' / 'lyrebird.exe'
        self.log = self.root / 'builds'
        self.env = {
            'HOME': str(self.root), 'TMPDIR': str(self.root),
            'PATH': f'{self.bin}{os.pathsep}{os.environ["PATH"]}',
            'CONEST_LYREBIRD_CACHE': str(self.cache),
            'TEST_PIN': COMMIT, 'TEST_LOG': str(self.log),
            'GIT_ALLOW_PROTOCOL': '', 'GOPROXY': 'off',
        }
        self.stub('git', r'''
case "$1" in
    clone) mkdir -p "${!#}" ;;
    -C) echo "$TEST_PIN" ;;
    *) exit 2 ;;
esac
''')
        self.stub('go', r'''
if [[ "$1" == version && "$2" == -m ]]; then
    cat "$3"
    exit "${TEST_VERIFY_EXIT:-0}"
fi
[[ "$1" == build ]] || exit 2
while [[ "$1" != -o ]]; do shift; done
echo "${CC:-$GOOS}" >> "$TEST_LOG"
printf 'fixture: go1.24\r\n\tbuild\tGOOS=%s\r\n\tbuild\tGOARCH=%s\r\n' \
    "$GOOS" "${TEST_ARCH:-$GOARCH}" > "$2"
exit "${TEST_EXIT:-0}"
''')

    def stub(self, name, body):
        path = self.bin / name
        path.write_text('#!/usr/bin/env bash\nset -eu\n' + body)
        path.chmod(0o755)

    def build(self, target='windows-x64', *, succeeds=True, **extra):
        result = subprocess.run(
            ['bash', str(BUILD), target, str(self.out)],
            cwd=self.root, env={**self.env, **extra},
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(result.returncode == 0, succeeds, result.stderr)

    def ndk(self, path):
        compiler = path / 'toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang'
        compiler.parent.mkdir(parents=True)
        compiler.touch(mode=0o755)
        return str(compiler)

    def test_android_ci_and_local_selection(self):
        for name in ('debug', 'release'):
            workflow = (ROOT / f'.github/workflows/{name}.yml').read_text()
            self.assertEqual(set(re.findall(r'ndk;([0-9.]+)', workflow)), {NDK})
        sdk = self.root / 'sdk'
        local = self.root / 'local'
        pinned_cc = self.ndk(sdk / 'ndk' / NDK)
        local_cc = self.ndk(local)
        self.out = self.root / 'liblyrebird.so'
        self.env.update(ANDROID_HOME=str(sdk), ANDROID_NDK_HOME=str(local))
        self.build('android-arm64')
        self.build('android-arm64', CI='true')
        self.build('android-arm64', CI='true')
        self.assertEqual(self.log.read_text().splitlines(), [local_cc, pinned_cc])

    def test_android_without_ambient_ndk(self):
        sdk = self.root / 'sdk'
        pinned_cc = self.ndk(sdk / 'ndk' / NDK)
        self.build('android-arm64', GITHUB_ACTIONS='true', ANDROID_SDK_ROOT=str(sdk))
        self.assertEqual(self.log.read_text().strip(), pinned_cc)

    def test_android_explicit_fallback_and_missing_compiler(self):
        local = self.root / 'ndk'
        self.build('android-arm64', CI='true', succeeds=False, ANDROID_NDK_ROOT=str(local))
        self.assertFalse(self.log.exists())
        local_cc = self.ndk(local)
        self.build('android-arm64', CI='true', ANDROID_NDK_ROOT=str(local))
        self.assertEqual(self.log.read_text().strip(), local_cc)

    def test_verified_cache_hit_and_corrupt_entry(self):
        self.build()
        expected = self.out.read_bytes()
        self.out.unlink()
        self.build()
        self.assertEqual(self.log.read_text().splitlines(), ['windows'])
        self.assertTrue(os.access(self.out, os.X_OK))
        cached = self.cache / f'windows-x64-{COMMIT}'
        cached.write_bytes(expected + b'corrupt')
        self.build()
        self.assertEqual(self.out.read_bytes(), expected)
        self.assertEqual(self.log.read_text().splitlines(), ['windows', 'windows'])

    def test_mismatched_target_even_when_digest_matches(self):
        self.out = self.root / 'lyrebird'
        self.build('linux-x64')
        cached = self.cache / f'linux-x64-{COMMIT}'
        expected = cached.read_bytes()
        for bad in (expected.replace(b'linux', b'windows'),
                    expected.replace(b'amd64', b'arm64'),
                    expected.replace(b'GOOS=', b'NO_OS=')):
            cached.write_bytes(bad)
            digest = hashlib.sha256(bad).hexdigest()
            Path(f'{cached}.sha256').write_text(f'{digest}  -\n')
            self.build('linux-x64')
            self.assertEqual(self.out.read_bytes(), expected)
        self.assertEqual(self.log.read_text().splitlines(), ['linux'] * 4)

    def test_unverified_legacy_cache_never_ships(self):
        self.cache.mkdir()
        cached = self.cache / f'windows-x64-{COMMIT}'
        cached.write_bytes(b'old')
        self.build()
        self.assertNotEqual(self.out.read_bytes(), b'old')
        self.assertEqual(self.log.read_text().splitlines(), ['windows'])
        self.assertFalse(list(self.cache.glob('.lyrebird.*')))

    def test_bad_output_does_not_replace_previous_bundle(self):
        self.out.parent.mkdir()
        self.out.write_bytes(b'previous')
        for failure in ({'TEST_EXIT': '1'}, {'TEST_ARCH': 'arm64'},
                        {'TEST_VERIFY_EXIT': '1'}):
            self.build(succeeds=False, **failure)
            self.assertEqual(self.out.read_bytes(), b'previous')
            self.assertEqual(list(self.out.parent.iterdir()), [self.out])
            self.assertFalse(any(self.cache.glob('*')))


if __name__ == '__main__':
    unittest.main()

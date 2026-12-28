"""Offline fixtures for python3 -B -m unittest tool/device_lab/test_android_upgrade.py."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parent))
import android_upgrade as upgrade  # noqa: E402


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def signer(digest='a' * 64, label='Signer #1', v3=False):
    return (
        'Verifies\nVerified using v2 scheme (APK Signature Scheme v2): true\n'
        f'Verified using v3 scheme (APK Signature Scheme v3): {str(v3).lower()}\n'
        f'Number of signers: 1\n{label} certificate SHA-256 digest: {digest}\n'
    )


def manifest(code=59, revision=0, package=upgrade.PACKAGE, debug=True, sdk=24, abi='arm64-v8a'):
    badging = (
        f"package: name='{package}' versionCode='{code}' versionName='fixture-debug'\n"
        f"sdkVersion:'{sdk}'\nnative-code: '{abi}'\n"
    )
    tree = (
        f'E: manifest (line=1)\n  A: package="{package}"\n'
        f'  A: android:versionCode(0x0101021b)=(type 0x10){code:#x}\n'
        f'  A: android:revisionCode(0x010104d5)=(type 0x10){revision:#x}\n'
        '  E: application (line=3)\n'
    )
    if debug:
        badging += 'application-debuggable\n'
        tree += '    A: android:debuggable(0x0101000f)=(type 0x12)0xffffffff\n'
    return badging, tree


class OfflineComparison(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.before = Path(temporary.name) / 'before.apk'
        self.after = Path(temporary.name) / 'after.apk'
        self.before.write_bytes(b'original')
        self.after.write_bytes(b'proposed')
        self.args = (self.before, self.after, sha(self.before), sha(self.after))

    def compare(self, *, candidate=None, certificate=None):
        def inspect(*cmd):
            path = next(x for x in cmd if isinstance(x, Path))
            before = path == self.before
            if cmd[0] == 'apksigner':
                return signer() if before or certificate is None else certificate
            self.assertEqual(cmd[:2], ('aapt', 'dump'))
            badge, xml = manifest() if before or candidate is None else candidate
            return badge if cmd[2] == 'badging' else xml

        with patch.object(upgrade, '_run', side_effect=inspect):
            return upgrade.compare(*self.args)

    def test_change_in_either_direction_requires_downgrade_for_the_reverse(self):
        for code, revision, allowed in ((58, 0, False), (60, 0, True), (59, 1, True)):
            with self.subTest(code=code, revision=revision):
                result = self.compare(candidate=manifest(code, revision))
                self.assertEqual(result['upgrade']['possible'], allowed)
                self.assertEqual(result['restore']['possible'], not allowed)
                self.assertFalse(result['reversible'])

    def test_standard_debug_only_and_exact_signer(self):
        self.assertTrue(self.compare()['reversible'])
        for metadata in (
            manifest(package='dev.conest.conest'), manifest(package=upgrade.PACKAGE + '.transportlab'),
            manifest(debug=False), manifest(abi='x86_64'), manifest(sdk=25),
            (manifest()[0], manifest()[1] + '  A: split="config.en"\n'),
            (manifest()[0], manifest()[1] + '  A: android:versionCodeMajor(0x01010576)=(type 0x10)0x1\n'),
            (manifest()[0], manifest()[1].replace('0x3b', '0x3c')),
            ('', ''),
        ):
            with self.subTest(metadata=metadata):
                self.assertFalse(self.compare(candidate=metadata)['reversible'])
        for report in (
            signer('b' * 64), signer().replace('signers: 1', 'signers: 2'),
            signer() + signer(), signer(label='Signer #2'), signer('abc'), '',
            signer() + 'Verified using v3.1 scheme (APK Signature Scheme v3.1): true\n',
        ):
            with self.subTest(report=report):
                result = self.compare(certificate=report)
                self.assertFalse(result['upgrade']['possible'])
                self.assertFalse(result['restore']['possible'])

    def test_cross_api_signer_disagreement_is_blocked(self):
        newest = signer(label='V3.0 Signer:', v3=True)
        old = signer('b' * 64, label='V2 Signer:')
        for fallback in (old, newest):
            with patch.object(upgrade, '_run', side_effect=[newest, fallback]):
                with self.assertRaisesRegex(ValueError, 'differs across'):
                    upgrade._certificate(self.after)

    def test_digest_required_before_inspection_and_files_must_stay_unchanged(self):
        with patch.object(upgrade, '_run') as command:
            for digest in ('', '0' * 64):
                with self.assertRaisesRegex(ValueError, 'SHA-256|digest'):
                    upgrade._inspect(self.before, digest)
            command.assert_not_called()

        def rewrite(*cmd):
            if cmd[0] == 'apksigner':
                self.before.write_bytes(b'changed')
                return signer()
            return manifest()[cmd[2] == 'xmltree']

        with patch.object(upgrade, '_run', side_effect=rewrite):
            with self.assertRaisesRegex(ValueError, 'changed during'):
                upgrade._inspect(self.before, self.args[2])

    def test_tool_error_no_paths_and_same_binary_rejected(self):
        with patch.object(upgrade.subprocess, 'run', side_effect=FileNotFoundError('private path')):
            result = upgrade.compare(*self.args)
            self.assertFalse(result['reversible'])
            self.assertNotIn('private path', json.dumps(result))
        self.args = (self.before, self.before, self.args[2], self.args[2])
        self.assertFalse(self.compare()['reversible'])


def android_jar():
    if not all(map(shutil.which, ['keytool', 'apksigner', 'aapt'])):
        return None
    sdk = Path(shutil.which('aapt')).resolve().parents[2]
    return next((sdk / 'platforms').glob('android-*/android.jar'), None)


@unittest.skipUnless(android_jar(), 'requires Android SDK and Java tools')
class InstalledTools(unittest.TestCase):
    def test_disposable_signed_apks_and_unsigned_rejection(self):
        # No app, real signing material, devices, downloads or persistent files.
        with tempfile.TemporaryDirectory(prefix='apk fixture ') as directory:
            root = Path(directory)
            env = dict(os.environ, FIXTURE_PASS=secrets.token_urlsafe(24))

            def run(*cmd):
                return subprocess.run(cmd, check=True, capture_output=True,
                                      text=True, env=env, timeout=30)

            signing = root / 'fixture.p12'
            run('keytool', '-J-Duser.home=' + directory, '-genkeypair', '-keystore', signing,
                '-storepass:env', 'FIXTURE_PASS', '-keyalg', 'RSA', '-keysize', '2048',
                '-validity', '1', '-dname', 'CN=Disposable Fixture', '-alias', 'fixture')
            lib = root / 'data/lib/arm64-v8a/libmock.so'
            lib.parent.mkdir(parents=True)
            lib.write_bytes(b'ABI label fixture')
            for name in ('original', 'proposed'):
                xml = root / 'AndroidManifest.xml'
                xml.write_text(
                    '<manifest xmlns:android="http://schemas.android.com/apk/res/android" '
                    'package="dev.conest.conest.debug" android:versionCode="59" '
                    f'android:versionName="{name}-debug">'
                    '<uses-sdk android:minSdkVersion="24" android:targetSdkVersion="35"/>'
                    '<application android:debuggable="true"/></manifest>', encoding='utf-8')
                unsigned = root / 'unsigned.apk'
                run('aapt', 'package', '-f', '-M', xml, '-I', android_jar(), '-F', unsigned,
                    root / 'data')
                run('apksigner', 'sign', '--ks', signing, '--ks-pass', 'env:FIXTURE_PASS',
                    '--out', root / f'{name}.apk', unsigned)
            a, b = root / 'original.apk', root / 'proposed.apk'
            before = {p: sha(p) for p in root.iterdir() if p.is_file()}
            report = json.loads(run(sys.executable, '-B', upgrade.__file__, a, b,
                                    '--original-sha256', sha(a), '--proposed-sha256', sha(b)).stdout)
            self.assertTrue(report['reversible'])
            self.assertFalse(report['deviceVerified'])
            self.assertFalse(report['dataRestoreVerified'])
            with self.assertRaisesRegex(ValueError, 'apksigner inspection failed'):
                upgrade._inspect(unsigned, sha(unsigned))
            self.assertEqual(before, {p: sha(p) for p in root.iterdir() if p.is_file()})


if __name__ == '__main__':
    unittest.main()

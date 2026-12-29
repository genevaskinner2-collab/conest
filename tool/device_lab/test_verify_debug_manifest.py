"""Synthetic fixtures for the pre-upload Debug APK check."""
from io import BytesIO
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import warnings
import zipfile

sys.path.insert(0, str(Path(__file__).parent))
import verify_debug_manifest as check  # noqa: E402


MANIFEST = b'''<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="dev.conest.conest.debug">
    <uses-permission android:name="android.permission.INTERNET"/>
    <uses-permission android:name="android.permission.RECORD_AUDIO"/>
    <application android:name="dev.conest.conest.ConestApplication" android:debuggable="true">
        <activity android:name="dev.conest.conest.MainActivity" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN"/>
                <category android:name="android.intent.category.LAUNCHER"/>
            </intent-filter>
            <intent-filter><action android:name="android.intent.action.SEND"/></intent-filter>
        </activity>
        <receiver android:name="dev.conest.conest.ConestBootReceiver" android:exported="true"/>
    </application>
</manifest>'''

ARM64 = b'\x7fELF\x02\x01\x01' + bytes(9) + b'\x03\0\xb7\0'
COMMON = {'AndroidManifest.xml': b'\x03\0\x08\0', 'classes.dex': b'dex\n',
          'lib/arm64-v8a/libflutter.so': ARM64}
DEBUG = {'assets/flutter_assets/kernel_blob.bin': b'\x90\xab\xcd\xef',
         'assets/flutter_assets/vm_snapshot_data': b'vm',
         'assets/flutter_assets/isolate_snapshot_data': b'isolate'}
PROFILE = {'lib/arm64-v8a/libapp.so': ARM64}


def apk(entries, duplicate=None):
    out = BytesIO()
    with zipfile.ZipFile(out, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        for name, body in entries.items():
            archive.writestr(name, body)
        if duplicate:
            with warnings.catch_warnings():
                warnings.filterwarnings('ignore', 'Duplicate name', UserWarning)
                archive.writestr(duplicate, entries[duplicate])
    out.seek(0)
    return out


class DebugManifestTest(unittest.TestCase):
    def assert_rejected(self, before, after):
        self.assertIn(before, MANIFEST)
        with self.subTest(change=after), self.assertRaises(check.Rejected):
            check.verify(MANIFEST.replace(before, after, 1), apk(COMMON | DEBUG), 'debug')

    def test_debug_and_profile_use_same_standard_manifest(self):
        for mode, files in [('debug', DEBUG), ('profile', PROFILE)]:
            check.verify(MANIFEST, apk(COMMON | files), mode)

    def test_raw_canary_requires_its_own_sandbox(self):
        xml = MANIFEST.replace(b'conest.debug"', b'conest.debug.raw"')
        check.verify(xml, apk(COMMON | DEBUG), 'debug', raw_canary=True)
        with self.assertRaises(check.Rejected):
            check.verify(MANIFEST, apk(COMMON | DEBUG), 'debug', raw_canary=True)
        with self.assertRaises(check.Rejected):
            check.verify(xml, apk(COMMON | DEBUG), 'debug')
        with self.assertRaises(check.Rejected):
            check.verify(xml, apk(COMMON | PROFILE), 'profile', raw_canary=True)

    def test_standalone_standard_package_only(self):
        for package in (b'dev.conest.conest', b'dev.conest.conest.debug.transportlab'):
            self.assert_rejected(b'dev.conest.conest.debug', package)
        for attribute in (b'android:sharedUserId="dev.test"', b'split="config.arm64"',
                          b'android:isFeatureSplit="true"', b'android:isSplitRequired="true"'):
            self.assert_rejected(b'<manifest ', b'<manifest ' + attribute + b' ')
        self.assert_rejected(b'<application ', b'<uses-split android:name="other"/><application ')
        self.assert_rejected(b'android.permission.INTERNET', b'android.permission.OTHER')
        self.assert_rejected(b'INTERNET"/>', b'INTERNET" android:maxSdkVersion="20"/>')

    def test_enabled_debug_app_with_native_bootstrap_required(self):
        self.assert_rejected(b'dev.conest.conest.ConestApplication', b'android.app.Application')
        for change in (b'', b'android:debuggable="false"', b'debuggable="true"'):
            self.assert_rejected(b'android:debuggable="true"', change)
        for attribute in (b'android:enabled="false"', b'android:hasCode="false"', b'android:testOnly="true"',
                          b'android:permission="example"', b'android:isSplitRequired="true"'):
            self.assert_rejected(b'<application ', b'<application ' + attribute + b' ')
        self.assert_rejected(b'</manifest>', b'<application/></manifest>')

    def test_main_must_be_exported_enabled_and_launchable(self):
        self.assert_rejected(b'dev.conest.conest.MainActivity', b'dev.conest.conest.debug.MainActivity')
        self.assert_rejected(b'android:exported="true"', b'android:exported="false"')
        self.assert_rejected(b'<activity ', b'<activity android:enabled="false" ')
        self.assert_rejected(b'<activity ', b'<activity android:permission="example" ')
        self.assert_rejected(b'category.LAUNCHER', b'category.DEFAULT')
        self.assert_rejected(b'action.MAIN', b'action.SEND')
        self.assert_rejected(b'<category ', b'</intent-filter><intent-filter><category ')
        self.assert_rejected(b'</application>',
                             b'<activity android:name="dev.conest.conest.MainActivity"/></application>')

    def test_wrong_and_mixed_modes_are_rejected(self):
        for mode, wrong in [('debug', PROFILE), ('profile', DEBUG), ('release', PROFILE),
                            ('', DEBUG), ('debug', DEBUG | PROFILE)]:
            with self.subTest(mode=mode), self.assertRaises(check.Rejected):
                check.verify(MANIFEST, apk(COMMON | wrong), mode)
        for name, body in DEBUG.items():
            with self.subTest(name=name), self.assertRaises(check.Rejected):
                check.verify(MANIFEST, apk(COMMON | PROFILE | {name: body}), 'profile')

    def test_missing_empty_and_duplicate_components_are_rejected(self):
        for mode, layout in [('debug', DEBUG), ('profile', PROFILE)]:
            entries = COMMON | layout
            for name in entries:
                incomplete = entries.copy()
                del incomplete[name]
                for data in (apk(incomplete), apk(entries | {name: b''}), apk(entries, name)):
                    with self.subTest(mode=mode, name=name), self.assertRaises(check.Rejected):
                        check.verify(MANIFEST, data, mode)

    def test_wrong_headers_and_architecture_are_rejected(self):
        for path, body in [('AndroidManifest.xml', MANIFEST), ('classes.dex', b'stub'),
                           ('lib/arm64-v8a/libflutter.so', b'stub'),
                           ('lib/arm64-v8a/libapp.so', ARM64[:-2] + b'\x3e\0'),
                           ('lib/arm64-v8a/libapp.so', b'\x90\xab\xcd\xef')]:
            with self.subTest(path=path), self.assertRaises(check.Rejected):
                check.verify(MANIFEST, apk(COMMON | PROFILE | {path: body}), 'profile')
        wrong = DEBUG | {'assets/flutter_assets/kernel_blob.bin': ARM64}
        with self.assertRaises(check.Rejected):
            check.verify(MANIFEST, apk(COMMON | wrong), 'debug')

    def test_cli_passes_only_selected_mode_and_redacts_failures(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'private-fixture.apk'

            def run(xml, *options):
                result = subprocess.run([sys.executable, '-B', check.__file__, path, *options],
                                        input=xml, capture_output=True, timeout=10)
                self.assertEqual(result.stdout, b'')
                self.assertNotIn(b'private', result.stderr)
                self.assertNotIn(b'Traceback', result.stderr)
                return result.returncode

            path.write_bytes(apk(COMMON | PROFILE).getvalue())
            self.assertEqual(run(MANIFEST, '--mode', 'profile'), 0)
            for args in [(), ('--mode', 'debug'), ('--mode', 'private-value'),
                         ('--mode', 'profile', '--private-value'),
                         ('--mode', 'debug', '--mode', 'profile')]:
                self.assertNotEqual(run(MANIFEST, *args), 0)
            for xml in (b'', b'<private-value>', b'\xff', MANIFEST.replace(b'debug', b'private-value'),
                        b'\xef\xbb\xbf' + MANIFEST + b' ' * check.MAX_XML,
                        b'<!DOCTYPE manifest>' + MANIFEST):
                self.assertEqual(run(xml, '--mode', 'profile'), 1)
            path.write_bytes(b'private-value')
            self.assertEqual(run(MANIFEST, '--mode', 'profile'), 1)
            path.unlink()
            self.assertEqual(run(MANIFEST, '--mode', 'profile'), 1)


if __name__ == '__main__':
    unittest.main()

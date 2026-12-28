"""Offline checks for Debug APK ABIs and packaged TDLib files. No build or network."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = (ROOT / '.github/workflows/debug.yml').read_text(encoding='utf-8')
GRADLE = (ROOT / 'android/app/build.gradle.kts').read_text(encoding='utf-8')


def job(name):
    return re.search(rf'^  {name}:\n.*?(?=^  [\w-]+:|\Z)', WORKFLOW, re.M | re.S)[0]


def step(name):
    return re.search(rf'^      - name: {name}\n.*?(?=^      - |^  [\w-]+:|\Z)',
                     WORKFLOW, re.M | re.S)[0]


def commands(name):
    return textwrap.dedent(step(name).split('run: |\n', 1)[1])


class DebugPackaging(unittest.TestCase):
    def test_only_standard_packages_before_upload(self):
        for platform, extension in [('Android', 'APK'), ('Windows', 'ZIP')]:
            build = step(f'Build {platform} TDLib for standard Debug')
            check = step(f'Verify {platform} TDLib and notices in the {extension}')
            action = job(platform.lower())
            for block in (build, check):
                self.assertIn('if: ${{ !inputs.isolated_lab }}', block)
                self.assertNotIn('secrets.', block)
                self.assertNotIn('CONEST_TELEGRAM_', block)
            self.assertLess(action.index(build), action.index(check))
            self.assertLess(action.index(check), action.index('actions/upload-artifact'))
        self.assertNotIn('tdlib', job('android-bootstrap').lower())
        self.assertNotIn('CONEST_ANDROID_TDLIB', job('android-bootstrap'))
        # Linux already ships its own library. All three builds retain the
        # Matrix feature and the separately packaged pluggable transport.
        self.assertIn('tool/build_tdlib.sh linux-x64', job('linux'))
        for target in ('android', 'linux', 'windows'):
            self.assertIn('--dart-define=CONEST_MATRIX=true', job(target))
            self.assertIn('tool/build_lyrebird.sh', job(target))

    def test_android_staging_requires_fresh_debug_opt_in(self):
        android = job('android')
        markers = ['Install the Android NDK', 'tool/build_tdlib_android.sh build/app/tdlib',
                   'CONEST_ANDROID_TDLIB=true', 'flutter build apk --debug',
                   'Verify Android TDLib and notices']
        indexes = [android.index(item) for item in markers]
        self.assertEqual(indexes, sorted(indexes))
        self.assertIn("echo 'CONEST_ANDROID_TDLIB=true' >> \"$GITHUB_ENV\"", android)
        self.assertRegex(GRADLE, r'val packageDebugTdlib = !isolatedLab &&\s+'
                         r'providers.environmentVariable\("CONEST_ANDROID_TDLIB"\).orNull == "true"')
        block = GRADLE.split('if (packageDebugTdlib) {', 1)[1].split('}', 1)[0]
        for kind in ('jniLibs', 'assets'):
            self.assertIn(f'sourceSets.getByName("debug").{kind}.srcDir('
                          f'layout.buildDirectory.dir("tdlib/{kind}"))', block)
            self.assertEqual(GRADLE.count(f'"tdlib/{kind}"'), 1)
        self.assertIn('if (packageDebugTdlib) keepDebugSymbols += "**/libtdjson.so"', GRADLE)

    def test_windows_staging_precedes_archive_and_verifies_both_members(self):
        windows = job('windows')
        markers = ['flutter build windows --profile', 'cp -a build/windows/x64/runner/Profile/.',
                   './tool/build_tdlib_windows.ps1 -Destination dist-stage/conest-debug-windows-x64',
                   'Compress-Archive', 'Verify Windows TDLib and notices', '-VerifyOnly']
        indexes = [windows.index(item) for item in markers]
        self.assertEqual(indexes, sorted(indexes))
        check = step('Verify Windows TDLib and notices in the ZIP')
        for token in ('shell: pwsh', 'tdjson.dll', 'tdjson-NOTICES.txt',
                      '$entries.Count -ne 1', 'ExtractToFile', '-Destination $check.FullName -VerifyOnly'):
            self.assertIn(token, check)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='tdlib workflow ')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for directory in ('dist', 'tool', 'build/app/tdlib', 'check'):
            (self.root / directory).mkdir(parents=True)
        self.env = dict(os.environ, GITHUB_RUN_NUMBER='123', CON_ANDROID_TARGETS='arm64-v8a,x86_64',
                        TMPDIR=str(self.root / 'check'))

    def archive(self, name, entries):
        with zipfile.ZipFile(self.root / 'dist' / name, 'w') as package:
            for path, body in entries.items():
                package.writestr(path, body)
            package.writestr('ignored/extra', b'extra')

    def test_only_standard_apk_uses_gradle_target_filters(self):
        # Capture the actual command, with the build replaced by a shell function.
        output = self.root / 'build/app/outputs/flutter-apk/app-debug.apk'
        output.parent.mkdir(parents=True)
        output.write_bytes(b'fixture')
        script = "flutter() { printf '%s\\n' \"$@\"; }\n" + commands('Build isolated debug APK')
        self.assertRegex(GRADLE, r'defaultConfig \{[^}]*ndk \{\s*abiFilters \+= conestAndroidTargets')
        self.assertIn('CON_ANDROID_TARGETS: arm64-v8a', job('android'))
        self.assertNotIn('disable-abi-filtering', job('android-bootstrap'))
        self.assertIn('CON_ANDROID_TARGETS: x86_64', job('android-bootstrap'))
        for isolated in ('false', 'true'):
            with self.subTest(isolated=isolated):
                result = subprocess.run(['bash', '-ec', script], cwd=self.root, timeout=5,
                                        env=dict(PATH=os.defpath, GITHUB_RUN_NUMBER='123',
                                                 CONEST_ISOLATED_LAB=isolated),
                                        capture_output=True, text=True, check=True)
                args = result.stdout.splitlines()
                self.assertEqual(args[:5], ['build', 'apk', '--debug', '--target-platform', 'android-arm64'])
                self.assertEqual([arg for arg in args if 'disable-abi-filtering' in arg],
                                 [] if isolated == 'true' else ['--android-project-arg=disable-abi-filtering=true'])

    def test_incompatible_profile_stops_before_builds(self):
        check = step('Check Android profile compatibility')
        self.assertIn(check, job('cadence'))
        self.assertIn('if: ${{ inputs.android_profile && inputs.isolated_lab }}', check)
        self.assertIn('exit 1', check)
        for platform in ('android', 'android-bootstrap', 'linux', 'windows'):
            self.assertIn('needs: cadence', job(platform))

    def test_profile_targets_the_debug_sandbox_and_preserves_feature_flags(self):
        output = self.root / 'build/app/outputs/flutter-apk/app-profile.apk'
        output.parent.mkdir(parents=True)
        output.write_bytes(b'profile')
        apk = self.root / 'dist/conest-debug-android-arm64-123.apk'
        script = "flutter() { printf '%s\n' \"$@\"; }\n" + commands('Build isolated debug APK')
        for isolated, staged in [('true', 'true'), ('false', 'false'), ('false', 'true')]:
            env = dict(PATH=os.defpath, GITHUB_RUN_NUMBER='123', CONEST_ISOLATED_LAB=isolated,
                       CONEST_ANDROID_TDLIB=staged, CONEST_ANDROID_LAB_PROFILE='true')
            result = subprocess.run(['bash', '-ec', script], cwd=self.root, timeout=5,
                                    env=env, capture_output=True, text=True)
            if isolated != 'false' or staged != 'true':
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(apk.exists())
                continue
            self.assertEqual(result.returncode, 0, result.stderr)
            args = result.stdout.splitlines()
            self.assertEqual(args[:5], ['build', 'apk', '--profile', '--target-platform', 'android-arm64'])
            self.assertIn('--android-project-arg=disable-abi-filtering=true', args)
            self.assertIn('--dart-define=CONEST_BUILD_CHANNEL=debug', args)
            self.assertIn('--dart-define=CONEST_MATRIX=true', args)
            self.assertNotIn('--release', args)
            self.assertEqual(apk.read_bytes(), b'profile')
        profile = GRADLE.split('getByName("profile") {', 1)[1].split('}', 1)[0]
        for field in ('applicationIdSuffix = ".debug"', 'signingConfig = signingConfigs.getByName("debug")',
                      'isDebuggable = true'):
            self.assertIn(field, profile)
        for kind in ('jniLibs', 'assets'):
            self.assertIn(f'sourceSets.getByName("profile").{kind}.srcDir', GRADLE)

    def test_final_manifest_and_flutter_mode_precede_upload(self):
        target = job('android')
        check = step('Verify standard Debug APK sandbox and Flutter layout')
        self.assertIn('if: ${{ !inputs.isolated_lab }}', check)
        self.assertIn("inputs.android_profile && 'profile' || 'debug'", check)
        self.assertIn('set -euo pipefail', check)
        self.assertIn('apkanalyzer" manifest print "$apk" |', check)
        self.assertIn('verify_debug_manifest.py "$apk" --mode "$MODE"', check)
        self.assertNotIn('secrets.', check)
        self.assertLess(target.index('flutter build apk'), target.index(check))
        self.assertLess(target.index(check), target.index('actions/upload-artifact'))

    def test_android_preupload_check_rejects_stray_plugin_abis(self):
        name = 'Verify standard Debug APK native ABIs'
        block = step(name)
        self.assertIn('if: ${{ !inputs.isolated_lab }}', block)
        self.assertNotIn('secrets.', block)
        android = job('android')
        self.assertLess(android.index('flutter build apk'), android.index(block))
        self.assertLess(android.index(block), android.index('actions/upload-artifact'))
        native = {f'lib/arm64-v8a/lib{lib}.so': b'stub'
                  for lib in ('flutter', 'conest_native', 'lyrebird', 'tdjson', 'plugin')}
        for targets, extra, valid in (
            ('arm64-v8a', (), True),
            ('arm64-v8a', ('armeabi-v7a',), False),
            ('arm64-v8a', ('x86_64',), False),
            ('arm64-v8a', ('armeabi-v7a', 'x86_64'), False),
            ('arm64-v8a,x86_64', (), False),
        ):
            with self.subTest(targets=targets, plugins=extra):
                entries = dict(native)
                entries.update({f'lib/{abi}/libplugin.so': b'stub' for abi in extra})
                self.archive('conest-debug-android-arm64-123.apk', entries)
                result = subprocess.run(['bash', '-ec', commands(name)], cwd=self.root,
                                        env=dict(self.env, CON_ANDROID_TARGETS=targets),
                                        capture_output=True, timeout=5)
                self.assertEqual(result.returncode == 0, valid, result.stderr)
                if not valid:
                    self.assertIn(b'APK native directories', result.stderr)

    def test_apk_verification_step_uses_archived_bytes_for_each_abi(self):
        # The helper's ELF checks have their own NDK fixtures. Assert which
        # bytes reach that helper when running the actual workflow commands.
        verifier = self.root / 'tool/build_tdlib_android.sh'
        verifier.write_text("""#!/bin/sh
set -eu
[ "$1" = --verify-only ] && [ "$3" = arm64-v8a,x86_64 ] || exit 1
[ "$(cat "$2/.tdlib")" = staged-manifest ]
[ "$(cat "$2/assets/tdjson-NOTICES.txt")" = licenses ]
for abi in arm64-v8a x86_64; do
  [ "$(cat "$2/jniLibs/$abi/libtdjson.so")" = "$abi" ]
done
""", encoding='utf-8')
        verifier.chmod(0o700)
        (self.root / 'build/app/tdlib/.tdlib').write_bytes(b'staged-manifest')
        script = commands('Verify Android TDLib and notices in the APK')
        entries = {'assets/tdjson-NOTICES.txt': 'licenses',
                   'lib/arm64-v8a/libtdjson.so': 'arm64-v8a', 'lib/x86_64/libtdjson.so': 'x86_64'}
        for damaged in (None, *entries):
            with self.subTest(damaged=damaged):
                files = dict(entries)
                if damaged:
                    files[damaged] = 'stale'
                self.archive('conest-debug-android-arm64-123.apk', files)
                result = subprocess.run(['bash', '-c', script], cwd=self.root, env=self.env,
                                        capture_output=True, timeout=10)
                self.assertEqual(result.returncode == 0, damaged is None, result.stderr)
                self.assertFalse(any((self.root / 'check').iterdir()))

    @unittest.skipUnless(shutil.which('pwsh'), 'requires PowerShell 7')
    def test_windows_verification_step_uses_archived_bytes(self):
        verifier = self.root / 'tool/build_tdlib_windows.ps1'
        verifier.write_text("""param([string]$Destination, [switch]$VerifyOnly)
if (!$VerifyOnly) { throw 'Expected verification only' }
foreach ($name in 'tdjson.dll', 'tdjson-NOTICES.txt') {
    if ((Get-Content -Raw (Join-Path $Destination $name)) -cne $name) { throw 'Wrong bytes' }
}
""", encoding='utf-8')
        script = commands('Verify Windows TDLib and notices in the ZIP')
        bundle = 'conest-debug-windows-x64'
        for damaged in (None, 'tdjson.dll', 'tdjson-NOTICES.txt'):
            files = {f'{bundle}/{name}': 'stale' if damaged == name else name
                     for name in ('tdjson.dll', 'tdjson-NOTICES.txt')}
            self.archive(bundle + '-123.zip', files)
            result = subprocess.run(['pwsh', '-NoProfile', '-Command', "$ErrorActionPreference='Stop'\n" + script],
                                    cwd=self.root, env=self.env, capture_output=True, timeout=15)
            self.assertEqual(result.returncode == 0, damaged is None, result.stderr)


if __name__ == '__main__':
    unittest.main()

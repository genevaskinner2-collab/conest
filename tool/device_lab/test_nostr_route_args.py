"""Offline stubs execute the lab's actual three platform launch functions."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).with_name("lab.sh").read_text()


def function(name):
    start = SOURCE.index(name + "() {")
    return SOURCE[start:SOURCE.index("\n}\n", start) + 3]


FUNCTIONS = "\n".join(function(name) for name in
                      ("account_preflight", "stage_accounts", "carrier_args",
                       "start_phone", "start_linux", "start_windows"))
FLAG = "--debug-nostr-route-diagnostics"


class NostrRouteArgsTest(unittest.TestCase):
    def test_strict_profiles_require_reversible_preparation_without_legacy_reset(self):
        begin = SOURCE.index('# A protected run needs')
        script = 'set -euo pipefail\n' + SOURCE[begin:SOURCE.index("\n# Android blocks", begin)]
        # Fail before any legacy path. The trap also catches commands whose
        # failures a legacy runner intentionally ignores.
        for code in (0, 17):
            with self.subTest(code=code), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                helper = root / 'prepare'
                helper.write_text('#!/bin/bash\n[[ "$*" == prepare ]] || exit 88\n'
                                  'echo prepared >> trace\nexit ' + str(code) + '\n')
                helper.chmod(0o700)
                stubs = 'stub() { echo unexpected >> trace; exit 97; }\n'
                stubs += ''.join(f'{name}() {{ stub; }}\n' for name in ('adb', 'rm', 'win'))
                run = subprocess.run(
                    ['bash', '-c', stubs + script], cwd=root,
                    env=dict(CONEST_LAB_ACCOUNT_HELPER=str(helper), FRESH='1',
                             EXISTING_ACCOUNTS_ONLY='1', PACKAGE='dev.conest.conest.debug',
                             ANDROID2='', LINUX_BUNDLE=str(root), WINDOWS_DIR='fixture'),
                    capture_output=True, timeout=5,
                )
                self.assertEqual(run.returncode, 1 if code else 0)
                self.assertEqual((root / 'trace').read_text(), 'prepared\n')

    def test_windows_report_is_read_from_the_active_bundle(self):
        begin = SOURCE.index('if [ "$WIN_ON" = 1 ] && wait_for "the Windows report"')
        report = SOURCE[begin:SOURCE.index("\nfi\n", begin) + 4]
        self.assertNotIn("scp", report)
        path = r"D:\approved lab\candidate-4"
        script = function("valid_windows_dir") + r"""
set -euo pipefail
valid_windows_dir "$WINDOWS_DIR" || exit 18
WIN_ON=1
win_report="$WINDOWS_DIR\\lab-report.json"
out=$PWD
wait_for() { return 0; }
win() { printf '%s' "$*"; }
""" + report
        for directory in [path, r"relative\file", r"D:\folder\..\old", r"D:\bad%HOME%",
                          r"D:\bad&dir", "D:\\bad\nname", r"D:\bad$dir", r"D:\dir."]:
            with self.subTest(directory=directory), tempfile.TemporaryDirectory() as root:
                result = subprocess.run(["bash", "-c", script], cwd=root,
                                        env={"WINDOWS_DIR": directory}, timeout=5)
                out = Path(root) / "windows.json"
                if directory == path:
                    self.assertEqual(result.returncode, 0)
                    self.assertEqual(out.read_text(), 'type "' + directory + '\\lab-report.json"')
                else:
                    self.assertEqual(result.returncode, 18)
                    self.assertFalse(out.exists())

    def test_private_stage_failure_still_requests_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            helper = root / "adapter"
            helper.write_text("""#!/usr/bin/env bash
echo "$*" >> trace
echo SENSITIVE-FIXTURE-OUTPUT >&2
case "$1" in stage) exit 7 ;; cleanup) exit 21 ;; esac
""")
            helper.chmod(0o700)
            script = "\n".join(function(f) for f in
                               ["stage_accounts", "cleanup_step", "cleanup_lab"]) + """
set -euo pipefail
EXISTING_ACCOUNTS_ONLY=1
CARRIERS=email
MATRIX_URL=
stay_on= screen_timeout= screen_timeout2=
trap cleanup_lab EXIT
stage_accounts lab-linux
echo unexpected >> trace
"""
            result = subprocess.run(["bash", "-c", script], cwd=root,
                                    env={"CONEST_LAB_ACCOUNT_HELPER": str(helper)},
                                    timeout=5, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual((root / "trace").read_text(), "stage lab-linux email\ncleanup\n")
            self.assertNotIn("SENSITIVE", result.stdout + result.stderr)
            self.assertIn("LAB_CLEANUP_FAILURE stage=private_accounts status=21", result.stderr)

    def test_strict_opt_in_on_actual_android_linux_windows_paths(self):
        ordinary = [(v, "0", "nostr", "nostr", "", "") for v in
                    (None, "", "0", "true", "01", "1;touch injected", "1")]
        matrix = "https://matrix.invalid"
        gate = [
            ("1", "1", "nostr", "nostr", matrix, ""),
            ("1", "1", "deltaChat", "email", matrix, "email"),
            ("0", "1", "matrix", "", "", "matrix"),
            ("1", "1", "", "nostr,email", "", "email"),
            ("1", "1", "", "nostr,email", matrix, "email,matrix"),
            ("0", "0", "matrix", "", matrix, ""),
        ]
        for value, strict, only, carriers, url, selection in ordinary + gate:
            with self.subTest(value=value, only=only, selection=selection), \
                    tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                helper = root / "adapter fixture"
                helper.write_text("""#!/usr/bin/env bash
echo 'SENSITIVE-OUTPUT' >&2
[[ -z "${MATRIX_PASSWORD+x}" ]] || exit 12
echo "$*:$MATRIX_URL:$MATRIX_TUNNEL" >>"$FIXTURE_ROOT/staged"
""")
                helper.chmod(0o700)
                for device in ("android", "linux", "windows"):
                    (root / f"lab-{device}").write_text("PRIVATE-MAIL")
                executable = root / "conest"
                executable.write_text("""#!/usr/bin/env python3
import json, os, pathlib, sys
root = pathlib.Path(os.environ['FIXTURE_ROOT'])
assert not {'SSHPASS', 'MATRIX_PASSWORD'}.intersection(os.environ)
(root/'linux.args').write_text(json.dumps(sys.argv[1:]))
report = next(a.split('=', 1)[1] for a in sys.argv[1:] if a.startswith('--debug-report='))
pathlib.Path(report+'.invite').write_text('fixture-invite')
""")
                executable.chmod(0o700)
                script = root / "fixture.sh"
                script.write_text("""set -euo pipefail
out=$FIXTURE_ROOT
LINUX_BUNDLE=$FIXTURE_ROOT
EMAIL_DIR=$FIXTURE_ROOT
linux_report=$FIXTURE_ROOT/linux.json
win_report='C:\\fixture\\windows.json'
WINDOWS_DIR='C:\\fixture'
WINDOWS=fixture
RUN=none
POWER=balanced
LINGER=0
DEADLINE=60
IDLE=0
WAIT=0
PACKAGE=dev.conest.conest.debug
FRESH=1
WIN_ON=1
android_report=files/report.json
contacts_each=2
RETICULUM=
CHATMAIL=UNUSED-DOMAIN
MATRIX_TUNNEL=8009
BACKGROUND=foreground
SCREEN=on
relay_arg=()
adb_root() { :; }
adb() {
  if [[ "$*" == *'am start'* ]]; then printf '%s\\n' "$@" >"$FIXTURE_ROOT/android.args"; fi
  if [[ "$*" == *'exec-out'* ]]; then printf 'fixture-invite'; fi
}
win() { :; }
sshpass() { :; }
cmd_escape() { printf '%s' "$1"; }
wait_for() {
  if [ -n "${linux_pid:-}" ]; then wait "$linux_pid"; linux_pid=; fi
  return 0
}
""" + FUNCTIONS + "\naccount_preflight\nstart_phone fixture lab-android ''\n"
                    "start_linux ''\nstart_windows ''\n")
                env = dict(PATH=os.environ["PATH"], FIXTURE_ROOT=str(root),
                           SSHPASS="PRIVATE-WINDOWS", MATRIX_PASSWORD="PRIVATE-MATRIX",
                           MATRIX_URL=url, CARRIERS=carriers, ONLY=only,
                           EXISTING_ACCOUNTS_ONLY=strict, CONEST_LAB_ACCOUNT_HELPER=str(helper))
                if value is not None:
                    env["NOSTR_ROUTE_DIAGNOSTICS"] = value
                result = subprocess.run(["bash", str(script)], env=env,
                                        capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                android = (root / "android.args").read_text()
                linux = json.loads((root / "linux.args").read_text())
                windows = (root / "start-windows.cmd").read_text()
                expected = 1 if value == "1" else 0
                self.assertEqual(android.count(FLAG), expected)
                self.assertEqual(linux.count(FLAG), expected)
                self.assertEqual(windows.count(FLAG), expected)
                self.assertIn("conestDebugArgs", android)
                self.assertIn("--debug-run=none", linux)
                self.assertIn("conest.exe", windows)
                self.assertNotIn("SENSITIVE", result.stdout + result.stderr)
                for argv in [android, " ".join(linux), windows]:
                    self.assertNotIn("PRIVATE-MAIL", argv)
                    self.assertNotIn("UNUSED-DOMAIN", argv)
                    self.assertNotIn("PRIVATE-WINDOWS", argv)
                    self.assertEqual("--debug-existing-accounts-only" in argv, strict == "1")
                    if strict == "1":
                        self.assertNotIn("--debug-carriers=", argv)
                        if carriers:
                            self.assertIn(f"--debug-existing-carriers={carriers}", argv)
                    self.assertEqual("--debug-existing-matrix" in argv, "matrix" in selection)
                    self.assertEqual("PRIVATE-MATRIX" in argv, strict == "0" and only == "matrix")
                if strict == "1":
                    expected_url = (url or "http://localhost:8009") if "matrix" in selection else ""
                    suffix = ":" + expected_url + ":" + ("8009" if expected_url else "")
                    expected_trace = ["preflight" + suffix]
                    if selection:
                        expected_trace.extend(f"stage lab-{device} {selection}{suffix}"
                                              for device in ("android", "linux", "windows"))
                    self.assertEqual((root / "staged").read_text().splitlines(), expected_trace)
                else:
                    self.assertFalse((root / "staged").exists())
                self.assertFalse((root / "injected").exists())


if __name__ == "__main__":
    unittest.main()

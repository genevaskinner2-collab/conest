"""Offline stubs execute the lab's actual three platform launch functions."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).with_name("lab.sh").read_text()


def function(name):
    start = SOURCE.index(name + "() {")
    return SOURCE[start:SOURCE.index("\n}\n", start) + 3]


def copy_helpers(root):
    for name in ("lab_endpoint.py", "windows_strict.ps1"):
        shutil.copyfile(Path(__file__).with_name(name), root / name)


FUNCTIONS = "\n".join(function(name) for name in
                      ("strict_adb", "strict_android_target", "strict_android_process",
                       "strict_instrument_preflight", "check_windows_pin", "account_preflight",
                       "stage_accounts", "carrier_args",
                       "start_phone", "start_linux", "start_legacy_windows",
                       "strict_task_command", "start_strict_windows", "start_windows"))
FLAG = "--debug-nostr-route-diagnostics"
PREPARATION = SOURCE[SOURCE.index("# Cleanup steps"):SOURCE.index("# Android blocks")]
PHONE_STUB = r"""
timeout() {
  [[ "$1 $2 $3 $4" = '-k 2 30 adb' ]] || return 88
  shift 4
  adb "$@"
}
adb_root() { echo grant >> "$FIXTURE_ROOT/phone"; }
adb() {
  echo "$*" >> "$FIXTURE_ROOT/phone"
  if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then
    [[ "$1 $2" = '-s fixture' && ! -v SSHPASS ]] || return 86
  fi
  case "$*" in
    *get-serialno) echo "${SERIAL_RESULT:-fixture}" ;;
    *get-current-user) echo "${USER_RESULT:-0}" ;;
    *'id -u') echo "${UID_RESULT:-10125}" ;;
    *pidof*)
      if [ -f "$FIXTURE_ROOT/stopped" ]; then echo inactive
      elif [ -f "$FIXTURE_ROOT/android.args" ]; then echo "${ACTIVE_PID:-42}"
      else echo "${PRIOR_PID:-inactive}"; fi ;;
    *'sh -c '*) [ "${STALE:-0}" = 0 ] || return 13 ;;
    *'am start '*)
      printf '%s\n' "$@" >"$FIXTURE_ROOT/android.args"
      printf 'Status: ok\r\nActivity: %s\r\n' "${ACTIVITY:-dev.conest.conest.debug/dev.conest.conest.MainActivity}"
      ;;
    *'am force-stop --user 0 '*) touch "$FIXTURE_ROOT/stopped" ;;
    *exec-out*) printf 'fixture-invite' ;;
    *) [ "$EXISTING_ACCOUNTS_ONLY" = 0 ] || return 87 ;;
  esac
}
"""


class NostrRouteArgsTest(unittest.TestCase):
    def test_strict_phone_is_bound_before_prepare_and_rechecked_before_stop(self):
        setup = SOURCE[SOURCE.index("# Android blocks"):SOURCE.index('\ntunnel_pid=""')]
        instruments = SOURCE[SOURCE.index('if [ "$EXISTING_ACCOUNTS_ONLY" = 1 ]; then\n  if [ -n "$instrument_helper"'):
                             SOURCE.index('\nif [ "$ORDER" = reverse')]
        script = r"""
set -euo pipefail
EXISTING_ACCOUNTS_ONLY=1 PACKAGE=dev.conest.conest.debug FRESH=1 ANDROID2= WIN_ON=1
MATRIX_URL= MATRIX_TUNNEL= CARRIERS= ONLY= RETICULUM= relay_arg=() out=$PWD
RUN=burst POWER=balanced LINGER=0 DEADLINE=60 IDLE=0 WAIT=0 contacts_each=2
android_report=files/conest-debug-report.json instrument_helper=
WINDOWS=fixture WINDOWS_DIR='C:\fixture'
win() { :; }
wait_for() { return 0; }
""" + PHONE_STUB + FUNCTIONS + "\naccount_preflight\n" + PREPARATION + setup + instruments + """
start_phone '' lab-android ''
ACTIVE_PID=${AT_EXIT_PID:-42}
UID_RESULT=${AT_EXIT_UID:-10125}
"""
        for override, stage in [
                ({}, "success"), ({"ANDROID_SERIAL": ""}, "preflight"),
                ({"SERIAL_RESULT": "different"}, "preflight"),
                ({"USER_RESULT": "10"}, "preflight"), ({"UID_RESULT": "0"}, "preflight"),
                ({"PRIOR_PID": "13"}, "preflight"), ({"RELAY": "private@host:80"}, "preflight"),
                ({"STALE": "1"}, "ready"), ({"ACTIVITY": "wrong"}, "launch"),
                ({"AT_EXIT_PID": "59"}, "ownership"), ({"AT_EXIT_UID": "10128"}, "ownership"),
                ({"AT_EXIT_PID": "inactive"}, "exited"), ({"ENERGY": "1"}, "preflight"),
                ({"SCREEN": "off"}, "preflight"), ({"BACKGROUND": "home"}, "preflight"),
                ({"SCREEN": "off", "ENERGY": "1", "WITH_INSTRUMENT": "1"}, "instrument"),
                ({"ENERGY": "1", "WITH_INSTRUMENT": "1", "FAIL_START": "1"}, "instrument-error")]:
            with self.subTest(case=override), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                helper = root / "adapter"
                copy_helpers(root)
                helper.write_text('#!/bin/bash\necho "$*" >> trace\n'
                                  'if [ "$1" = preflight ]; then printf "%064d\\n" 1; fi\n')
                helper.chmod(0o700)
                env = dict(PATH=os.environ["PATH"], FIXTURE_ROOT=folder, ANDROID_SERIAL="fixture",
                           CONEST_LAB_ACCOUNT_HELPER=str(helper), SSHPASS="private")
                env.update(override)
                if "WITH_INSTRUMENT" in env:
                    instrument = root / "instrument"
                    instrument.write_text('#!/bin/bash\necho "instrument-$1" >> trace\n'
                                          '[[ "$1" != start || "${FAIL_START:-0}" = 0 ]]\n')
                    instrument.chmod(0o700)
                    env["CONEST_LAB_INSTRUMENT_HELPER"] = str(instrument)
                run = subprocess.run(["bash", "-c", script], cwd=root, env=env,
                                     capture_output=True, timeout=5, text=True)
                self.assertEqual(run.returncode == 0, stage in ("success", "exited", "instrument"), run.stderr)
                self.assertNotIn("private@", run.stdout + run.stderr)
                trace = (root / "trace").read_text().splitlines() if (root / "trace").exists() else []
                calls = (root / "phone").read_text() if (root / "phone").exists() else ""
                self.assertNotRegex(calls, 'grant|stayon|keyguard|settings put|rm -f|battery')
                self.assertEqual("prepare" in trace, stage != "preflight")
                self.assertEqual(trace.count("cleanup"), int(stage != "preflight"))
                self.assertEqual("am start" in calls, stage not in ("ready", "preflight", "instrument-error"))
                self.assertEqual("force-stop" in calls, stage in ("success", "instrument"))
                if stage.startswith("instrument"):
                    self.assertEqual(trace[-2:], ["instrument-cleanup", "cleanup"])
                    self.assertEqual("instrument-background" in trace, stage == "instrument")
                if stage == "ownership":
                    self.assertIn("stage=android_app", run.stderr)

    def test_strict_profiles_require_reversible_preparation_without_legacy_reset(self):
        script = 'set -euo pipefail\n' + PREPARATION
        # Fail before any legacy path. The trap also catches commands whose
        # failures a legacy runner intentionally ignores.
        for code, cleanup in [(0, 0), (17, 0), (0, 22), (17, 22)]:
            with self.subTest(code=code, cleanup=cleanup), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                helper = root / 'prepare'
                helper.write_text('#!/bin/bash\necho "$*" >> trace\necho SENSITIVE >&2\n'
                                  f'case "$*" in prepare) exit {code} ;; cleanup) exit {cleanup} ;; esac\n')
                helper.chmod(0o700)
                stubs = 'stub() { echo unexpected >> trace; exit 97; }\n'
                stubs += ''.join(f'{name}() {{ stub; }}\n' for name in ('adb', 'rm', 'win'))
                run = subprocess.run(
                    ['bash', '-c', stubs + script], cwd=root,
                    env=dict(CONEST_LAB_ACCOUNT_HELPER=str(helper), FRESH='1',
                             EXISTING_ACCOUNTS_ONLY='1', PACKAGE='dev.conest.conest.debug',
                             ANDROID2='', LINUX_BUNDLE=str(root), WINDOWS_DIR='fixture',
                             tunnel_ports='7777', screen_timeout='1', stay_on='1'),
                    capture_output=True, timeout=5,
                )
                self.assertEqual(run.returncode, 1 if code else cleanup, run.stderr)
                self.assertEqual((root / 'trace').read_text(), 'prepare\ncleanup\n')
                self.assertNotIn(b'SENSITIVE', run.stdout + run.stderr)
                self.assertEqual(b'stage=private_accounts status=22' in run.stderr, bool(cleanup))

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
            script = function("stage_accounts") + """
set -euo pipefail
EXISTING_ACCOUNTS_ONLY=1
CARRIERS=email
MATRIX_URL=
""" + PREPARATION + """
stage_accounts lab-linux
echo unexpected >> trace
"""
            result = subprocess.run(["bash", "-c", script], cwd=root,
                                    env={"CONEST_LAB_ACCOUNT_HELPER": str(helper)},
                                    timeout=5, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual((root / "trace").read_text(), "prepare\nstage lab-linux email\ncleanup\n")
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
                copy_helpers(root)
                helper = root / "adapter fixture"
                helper.write_text("""#!/usr/bin/env bash
echo 'SENSITIVE-OUTPUT' >&2
[[ -z "${MATRIX_PASSWORD+x}" ]] || exit 12
echo "$*:$MATRIX_URL:$MATRIX_TUNNEL" >>"$FIXTURE_ROOT/staged"
if [ "$1" = preflight ]; then printf "%064d\\n" 1; fi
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
win() { :; }
sshpass() { :; }
strict_remote() { :; }
cmd_escape() { printf '%s' "$1"; }
wait_for() {
  if [ -n "${linux_pid:-}" ]; then wait "$linux_pid"; linux_pid=; fi
  return 0
}
""" + PHONE_STUB + FUNCTIONS + "\naccount_preflight\nstart_phone fixture lab-android ''\n"
                    "start_linux ''\nstart_windows ''\n")
                env = dict(PATH=os.environ["PATH"], FIXTURE_ROOT=str(root),
                           SSHPASS="PRIVATE-WINDOWS", MATRIX_PASSWORD="PRIVATE-MATRIX",
                           MATRIX_URL=url, CARRIERS=carriers, ONLY=only, ANDROID_SERIAL="fixture",
                           EXISTING_ACCOUNTS_ONLY=strict, CONEST_LAB_ACCOUNT_HELPER=str(helper))
                if value is not None:
                    env["NOSTR_ROUTE_DIAGNOSTICS"] = value
                result = subprocess.run(["bash", str(script)], env=env,
                                        capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                android = (root / "android.args").read_text()
                linux = json.loads((root / "linux.args").read_text())
                windows = (root / ("launch.args" if strict == "1" else "start-windows.cmd")).read_text()
                expected = 1 if value == "1" else 0
                self.assertEqual(android.count(FLAG), expected)
                self.assertEqual(linux.count(FLAG), expected)
                self.assertEqual(windows.count(FLAG), expected)
                self.assertIn("conestDebugArgs", android)
                self.assertIn("--debug-run=none", linux)
                self.assertIn("conest.exe", windows)
                self.assertEqual((root / "linux.log").exists(), strict == "0")
                if strict == "1":
                    commands = (root / "phone").read_text()
                    self.assertNotRegex(commands, r"force-stop|grant|rm -f|settings put|stayon")
                    self.assertIn("am start -W --user 0", commands)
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

    def test_strict_windows_owns_only_its_disposable_task(self):
        begin = SOURCE.index('if [ "$EXISTING_ACCOUNTS_ONLY" = 0 ]; then\n  # Only legacy')
        finish = SOURCE[begin:SOURCE.index('\nfi\n', begin) + 4]
        script = r"""
set -euo pipefail
EXISTING_ACCOUNTS_ONLY=1
WINDOWS_DIR='D:\approved lab\trial' WINDOWS=fixture
RUN=none POWER=balanced LINGER=0 DEADLINE=60 IDLE=0 WAIT=0 contacts_each=2
MATRIX_URL= CARRIERS= ONLY= RETICULUM= relay_arg=() out=$PWD
helper() { echo "$*" >> trace; }
CONEST_LAB_ACCOUNT_HELPER=helper
windows_trial=$(printf '%064d' 1)
wait_for() { return 0; }
win() {
  if [ "$*" = "exit 0" ]; then return 0; fi
  echo "$*" >> trace
  case "$FAIL:$*" in
    reserve:mkdir*) return 9 ;;
    register:powershell*'-Preflight'*) return 0 ;;
    register:powershell*'-Cleanup'*) return 0 ;;
    register:powershell*) return 14 ;;
    cleanup:powershell*'-Cleanup'*) return 17 ;;
  esac
}
strict_remote() { echo "upload ${!#}" >> trace; [ "$FAIL" != upload ] || return 12; }
""" + FUNCTIONS + PREPARATION + "check_windows_pin\nstart_windows '' 'invite%20|test'\n" + finish
        for failure, status in [("", 0), ("reserve", 1), ("upload", 12),
                                ("register", 14), ("cleanup", 17)]:
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                copy_helpers(root)
                run = subprocess.run(["bash", "-c", script], cwd=root, env={"FAIL": failure},
                                     timeout=5, capture_output=True, text=True)
                self.assertEqual(run.returncode, status, run.stderr)
                lines = (root / "trace").read_text().splitlines()
                self.assertEqual((lines[0], lines[-1]), ("prepare", "cleanup"))
                for line in lines[1:-1]:
                    self.assertNotRegex(line, 'netsh|Get-Process|schtasks|rmdir /S')
                ids = set(re.findall(r"ConestLab-\d+-\d+-\d+", "\n".join(lines)))
                self.assertEqual(len(ids), 1)
                name = ids.pop()
                self.assertTrue(all(name in line for line in lines[1:-1]))
                if failure == "reserve":
                    self.assertEqual(len(lines), 3)
                    continue
                self.assertEqual(sum("-Cleanup" in line for line in lines), int(failure != "upload"))
                self.assertEqual(sum(" rmdir " in line for line in lines), int(failure != "cleanup"))
                if failure == "cleanup":
                    self.assertIn("stage=windows_task status=17", run.stderr)
                    self.assertFalse(any(" del " in line for line in lines))
                args = (root / "launch.args").read_text().splitlines()
                self.assertEqual(args[0], r"D:\approved lab\trial\conest.exe")
                self.assertIn("invite%20|test", args[1])
                self.assertIn(name + ".json", args[1])
                task = (root / "lab-task.ps1").read_text()
                self.assertNotRegex(task, "-Force|Get-Process|Stop-Process|netsh")
                for assertion in ("-Execute $exe -Argument $launch", "$task.Description -cne",
                                  "$task.Actions[0].Execute -cne", "$task.Actions[0].Arguments -cne",
                                  "Stop-ScheduledTask -InputObject $task",
                                  "Unregister-ScheduledTask -InputObject $task"):
                    self.assertIn(assertion, task)


if __name__ == "__main__":
    unittest.main()

"""Offline Windows launch approval and transport tests. No network or tasks."""
import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

if __package__:
    from .test_nostr_route_args import copy_helpers, function
    from .windows_qualification import PORTABLE_MARKER
else:
    from test_nostr_route_args import copy_helpers, function
    from windows_qualification import PORTABLE_MARKER


SCRIPT = Path(__file__).with_name("windows_strict.ps1").read_bytes()
FUNCTIONS = "\n".join(function(name) for name in (
    "strict_ssh_options", "strict_remote", "win", "check_windows_pin",
    "account_preflight", "strict_task_command", "start_strict_windows"))


def SHA(data):
    return hashlib.sha256(data).hexdigest()


PIN_FIELDS = ["conest-windows-trial-v1", "S-1-5-21-1-2-3-1001", r"D:\fixture",
              SHA(b"runner"), SHA(b"app"), SHA(b"native"), ""]
PIN = SHA("\n".join(PIN_FIELDS).encode())
STUBS = r"""
set -euo pipefail
EXISTING_ACCOUNTS_ONLY=1 WIN_ON=1 WINDOWS_DIR='D:\fixture' PACKAGE=dev.conest.conest.debug
ANDROID_SERIAL=fixture FRESH=1 ANDROID2= CARRIERS= ONLY=matrix RELAY= RETICULUM=
WINDOWS=${WINDOWS:-tester@fixture} MATRIX_URL=${MATRIX_URL:-https://matrix.invalid}
MATRIX_TUNNEL= out=$PWD
strict_android_target() { :; }
strict_android_process() { echo inactive; }
strict_instrument_preflight() { :; }
stage_accounts() { echo stage >> trace; }
timeout() {
  printf '%s\n' "$*" >> trace
  printf 'UNTRUSTED-ENDPOINT' >&2
  if [[ "$*" == *-Preflight* && -n "${REMOTE_FAILURE:-}" ]]; then return "$REMOTE_FAILURE"; fi
  [ -z "${REJECT_HOST:-}" ] || return 255
}
""" + FUNCTIONS + "\naccount_preflight\n"


class WindowsStrictTest(unittest.TestCase):
    def exercise(self, environment=None, extra="", bad_script=False):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            copy_helpers(root)
            if bad_script:
                (root / "windows_strict.ps1").write_bytes(b"changed")
            helper = root / "adapter"
            helper.write_text(r"""#!/bin/bash
case "$*" in
  preflight) printf '%s\n' "$APPROVAL" ;;
  "verify-windows lab-windows")
    echo verified >>trace
    echo UNTRUSTED-ENDPOINT
    echo UNTRUSTED-ENDPOINT >&2
    exit "${ATTEST_STATUS:-0}" ;;
  *) exit 92 ;;
esac
""")
            helper.chmod(0o700)
            env = dict(PATH=os.environ["PATH"], CONEST_LAB_ACCOUNT_HELPER=str(helper),
                       CONEST_LAB_GATE="1", CONEST_WINDOWS_TRIAL_PIN=PIN, APPROVAL=PIN)
            env.update(environment or {})
            result = subprocess.run(["bash", "-c", STUBS + extra], cwd=root, env=env,
                                    capture_output=True, timeout=5, text=True)
            self.assertNotIn("UNTRUSTED-ENDPOINT", result.stdout + result.stderr)
            self.assertNotIn(PIN, result.stdout + result.stderr)
            trace = root / "trace"
            return result.returncode, trace.read_text().splitlines() if trace.exists() else []

    def test_routine_requires_explicit_gate_and_run_id(self):
        for env in (dict(CONEST_LAB_WINDOWS_ROUTINE="other"),
                    dict(CONEST_LAB_WINDOWS_ROUTINE="1"),
                    dict(CONEST_LAB_WINDOWS_ROUTINE="1", CONEST_LAB_RUN_ID="other"),
                    dict(CONEST_LAB_WINDOWS_ROUTINE="1", CONEST_LAB_RUN_ID="20261230T010203Z-321-0",
                         CONEST_LAB_GATE="0")):
            with self.subTest(fields=tuple(env)):
                status, calls = self.exercise(env)
                self.assertNotEqual(status, 0)
                self.assertFalse(calls)

    def test_routine_matches_the_live_task_after_the_invite(self):
        script = function("start_windows") + r"""
RUN=burst POWER=balanced LINGER=1 DEADLINE=60 IDLE=0 WAIT=0 contacts_each=2 relay_arg=()
win() {
  if [[ "$1" == type* ]]; then
    echo read >>trace
    case "$INVITE" in
      unreadable) return 1 ;;
      empty) return 0 ;;
      oversized) printf '%016385d' 1 ;;
      *) echo invite ;;
    esac
  fi
}
carrier_args() { echo --debug-existing-accounts-only; }
start_strict_windows() { echo launch >>trace; }
wait_for() { echo ready >>trace; [[ "$INVITE" != missing ]]; }
start_windows ""
echo paired >>trace
"""
        for mode, invite, code, tail in (
            ("0", "valid", "0", ["launch", "ready", "read", "paired"]),
            ("1", "valid", "0", ["launch", "ready", "read", "verified", "paired"]),
            ("1", "valid", "1", ["launch", "ready", "read", "verified"]),
            ("1", "missing", "0", ["launch", "ready"]),
            ("1", "empty", "0", ["launch", "ready", "read"]),
            ("1", "unreadable", "0", ["launch", "ready", "read"]),
            ("1", "oversized", "0", ["launch", "ready", "read"]),
        ):
            with self.subTest(mode=mode, invite=invite, exit=code):
                fields = dict(CONEST_LAB_WINDOWS_ROUTINE=mode, CONEST_LAB_RUN_ID="20261230T010203Z-321-0",
                              INVITE=invite, ATTEST_STATUS=code)
                status, calls = self.exercise(fields, script)
                self.assertEqual(status == 0, "paired" in tail)
                self.assertEqual(calls[1:], tail)

    def test_denies_invalid_endpoint_or_gate_approval_before_ssh(self):
        for bad in [{"CONEST_WINDOWS_TRIAL_PIN": ""}, {"APPROVAL": ""},
                    {"CONEST_WINDOWS_TRIAL_PIN": SHA(b"other")}, {"APPROVAL": "z" * 64},
                    {"WINDOWS": "user:secret@fixture"}, {"WINDOWS": "-other"},
                    {"MATRIX_URL": "http://matrix.invalid:8008"},
                    {"MATRIX_URL": "https://user:secret@matrix.invalid"},
                    {"MATRIX_URL": "https://matrix.invalid?token=hidden"}]:
            with self.subTest(fields=tuple(bad)):
                status, calls = self.exercise(bad)
                self.assertNotEqual(status, 0)
                self.assertEqual(calls, [])
        status, calls = self.exercise(bad_script=True)
        self.assertNotEqual(status, 0)
        self.assertEqual(calls, [])
        self.assertEqual(self.exercise({"CONEST_WINDOWS_TRIAL_PIN": "", "CONEST_LAB_GATE": "0"})[0], 0)

    def test_trial_identity_covers_user_root_and_three_expected_components(self):
        ps = SCRIPT.decode()
        self.assertIn("@('conest-windows-trial-v1', $sid, $root, $runner, $app, $native, '')", ps)
        self.assertIn(SHA(PORTABLE_MARKER), ps)
        for index in range(1, 6):
            fields = PIN_FIELDS.copy()
            fields[index] += "1"
            status, calls = self.exercise({"APPROVAL": SHA("\n".join(fields).encode())})
            self.assertNotEqual(status, 0)
            self.assertFalse(calls)

    def test_failed_host_check_prevents_upload_and_start(self):
        status, calls = self.exercise({"REJECT_HOST": "1"}, "echo unexpected >> trace\n")
        self.assertNotEqual(status, 0)
        self.assertEqual(len(calls), 1)
        self.assertTrue(calls[0].endswith("tester@fixture exit 0"))

    def test_bounded_pinned_start_and_recovery(self):
        status, calls = self.exercise(extra=r"""
windows_task=ConestLab-1-2-3
start_strict_windows 'fixture'
strict_task_command -Cleanup
""")
        self.assertEqual(status, 0)
        self.assertEqual(len(calls), 6)
        self.assertIn("sshpass -e scp ", calls[1])
        self.assertIn("-Preflight", calls[2])
        self.assertEqual(calls[3], "stage")
        launch = SHA(b"D:\\fixture\\conest.exe\nfixture\n")
        for line in (calls[0], calls[1], calls[2], *calls[4:]):
            self.assertIn("-k 2 60 sshpass -e", line)
            self.assertIn("StrictHostKeyChecking=yes", line)
            self.assertIn("UpdateHostKeys=no", line)
            self.assertNotIn("accept-new", line)
        for line in (calls[2], *calls[4:]):
            self.assertNotIn("ExecutionPolicy", line)
            check, invoke = line.split("& $p ")
            self.assertEqual(check.count("[IO.File]::OpenRead"), 2)
            self.assertEqual(check.count("Get-FileHash -InputStream"), 2)
            for pin in (SHA(SCRIPT), launch):
                self.assertIn(f"-ne '{pin}'", check)
                self.assertIn(pin, invoke)
            self.assertIn(PIN, invoke)
            self.assertIn("if (-not $?) { exit 1 }", invoke)
        self.assertNotIn("-Cleanup", calls[4])
        self.assertIn("-Cleanup", calls[5])

    def test_modified_script_after_preflight_never_reaches_upload(self):
        status, calls = self.exercise(extra=r"""
windows_task=ConestLab-1-2-3
echo changed >> windows_strict.ps1
start_strict_windows 'fixture'
""")
        self.assertNotEqual(status, 0)
        self.assertEqual(len(calls), 1)

    def test_denied_or_timed_out_trial_cannot_receive_an_account(self):
        for failure in ("1", "124", "255"):
            with self.subTest(failure=failure):
                status, calls = self.exercise({"REMOTE_FAILURE": failure}, r"""
windows_task=ConestLab-1-2-3
start_strict_windows 'fixture'
""")
                self.assertEqual(status, int(failure))
                self.assertEqual(len(calls), 3)
                self.assertIn("-Preflight", calls[-1])
                self.assertNotIn("stage", calls)

    def test_registered_principal_must_match_the_enrolled_sid(self):
        ps = SCRIPT.decode()
        task = ps[ps.index("function Get-TrialTask"):ps.index("function Invoke-Trial")]
        self.assertIn("!(Test-TrialPrincipal $task.Principal.UserId)", task)
        principal = task[task.index("function Test-TrialPrincipal"):]
        self.assertIn("if ($Id -ceq $sid) { return $true }", principal)
        self.assertEqual(principal.count("return $true"), 1)
        self.assertIn("$Id -ine $identity.Name -and $Id -ine $env:USERNAME", principal)
        self.assertIn("[Security.Principal.NTAccount]::new($Id)", principal)
        self.assertIn(
            "return ($account.Translate([Security.Principal.SecurityIdentifier]).Value -ceq $sid)",
            principal,
        )

    def test_task_authority_and_receipt_precede_dispatch_and_cleanup(self):
        ps = SCRIPT.decode()
        self.assertNotRegex(ps, r"(?i)Invoke-Expression|(?:Get|Stop)-Process|netsh| -Force\b")
        for check in ("$task.Principal.UserId", "$task.Principal.LogonType",
                      "$task.Actions[0].Arguments", "$task.Description", "$task.Triggers"):
            self.assertIn(check, ps)
        operations = ("'scheduler.lock'", "[Guid]::NewGuid()", "Assert-FreshProfile\n",
                      "if ($Preflight) { return }", "Open($receipt, [IO.FileMode]::CreateNew",
                      "$handle.Flush($true)", "Register-ScheduledTask -TaskPath", "Start-ScheduledTask")
        self.assertEqual([ps.index(s) for s in operations], sorted(ps.index(s) for s in operations))
        self.assertLess(ps.index("Missing receipt"), ps.index("Stop-ScheduledTask"))
        self.assertLess(ps.index("Unregister-ScheduledTask"), ps.index("Task still registered"))
        self.assertLess(ps.index("Task still registered"), ps.index("[IO.File]::Delete($receipt)"))
        self.assertEqual(len(re.findall(r"for \(\$i = 0; \$i -lt (?:20|40);", ps)), 2)


if __name__ == "__main__":
    unittest.main()

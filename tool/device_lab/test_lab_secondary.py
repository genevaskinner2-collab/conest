"""Exercise the actual Android lab phases against a private, fake SDK."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


LAB = Path(__file__).with_name("lab.sh").resolve()
SOURCE = LAB.read_text()
NAME = "ConestTrial" + "abc123" * 4
RECEIPT = f"10:1010125:38:{NAME}\n"
PACKAGE = "dev.conest.conest.debug"


def section(start, end):
    offset = SOURCE.index(start)
    return SOURCE[offset:SOURCE.index(end, offset)]


def function(name):
    return section(name + "() {", "\n}\n") + "\n}\n"


# Use the runner's exported functions, including the bounded child shells.
# Only Windows is stubbed here. PATH contains no real adb or network tools.
RUN = (
    "set -euo pipefail\n" +
    section("EXISTING_ACCOUNTS_ONLY=${", "strict_ssh_options() {") +
    "".join(function(name) for name in (
        "account_preflight", "stage_accounts", "strict_now", "carrier_args",
        "wait_for", "start_phone", "strict_probe", "strict_collect")) +
    r"""
WIN_ON=1 WINDOWS_DIR='C:\fixture' ANDROID2= FRESH=1
MATRIX_URL= MATRIX_TUNNEL= CARRIERS=email ONLY= RELAY= RETICULUM= TUNNELS=4242
RUN=burst POWER=balanced LINGER=0 DEADLINE=60 IDLE=0 WAIT=0 contacts_each=2
android_report=files/conest-debug-report.json win_report=fixture out=$PWD
relay_arg=()
check_windows_pin() { [[ "$windows_trial" = fixture-pin ]]; }
win() { if [[ "$1" = type* ]]; then echo windows; fi; }
export -f win
account_preflight
""" + section("# Cleanup steps", "# Android blocks") + r"""
strict_now
strict_until=$((strict_time + 7))
acquire_strict_tunnels
start_phone '' lab-android ''
[[ "$phone_invite" = fixture-invite ]]
strict_collect
[[ "$(<android.json)" = fixture-report ]]
"""
)

OWNER = r"""#!/bin/bash
set -eu
echo "owner $*" >>trace
echo PRIVATE >&2
case "$1" in
  preflight) echo fixture-pin ;;
  prepare)
    : >prepared
    printf '%s' "$RECEIPT"
    [[ $FAULT != prepare ]] ;;
  stage) : >staged ;;
  cleanup) : >restored ;;
  *) exit 17 ;;
esac
"""

ADB = r"""#!/bin/bash
set -eu
[[ "$1 $2" = '-s fixture' && ! -v SSHPASS ]] || exit 92
shift 2
echo "$*" >> trace
selected=0 serial=38 label="$NAME" uid=10125
kind=android.os.usertype.full.SECONDARY
if [[ -f prepared && $MODE = 1 ]]; then
  selected=10 uid=1010125
  case "$FAULT" in
    reused) serial=39 ;;
    replaced) label=ConestTrial000000000000000000000000 ;;
    profile) kind=android.os.usertype.profile.MANAGED ;;
    stage) [[ ! -f staged ]] || serial=39 ;;
    invite_probe) [[ ! -f process_checked ]] || serial=39 ;;
    invite) [[ ! -f invite_test ]] || serial=39 ;;
    report_probe) [[ ! -f read_invite ]] || serial=39 ;;
    report) [[ ! -f report_test ]] || serial=39 ;;
    stop) [[ ! -f read_report ]] || serial=39 ;;
    reverse) [[ ! -f reverse_list ]] || serial=39 ;;
  esac
fi
scope="run-as $PACKAGE"
if [[ "$MODE" = 1 ]]; then scope+=" --user $selected"; fi
command='set -eu; u=$(am get-current-user); test "$u" = '"$selected"'; echo "$u"; '
command+='echo __conest_part__; pm list users; echo __conest_part__; dumpsys user; echo __conest_part__; '
command+="pm list packages -U --user $selected $PACKAGE; echo __conest_end__"
answer() {
case "$*" in
  "shell $command")
    [[ "$#" = 2 ]] || exit 92
    answer shell am get-current-user
    echo __conest_part__
    answer shell pm list users
    echo __conest_part__
    [[ $FAULT != omitted ]] || echo __conest_part__
    answer shell dumpsys user
    echo __conest_part__
    answer shell pm list packages -U --user "$selected" "$PACKAGE"
    [[ $FAULT = truncated ]] || echo __conest_end__
    [[ $FAULT != failed ]] || exit 42
    [[ $FAULT != extra_line ]] || echo suffix ;;
  get-serialno)
    if [[ -f prepared && $FAULT = device ]]; then echo other; else echo fixture; fi ;;
  'shell am get-current-user')
    if [[ -f prepared && $FAULT = foreground ]]; then echo 0; else echo "$selected"; fi ;;
  'shell pm list users'|'shell dumpsys user')
    details=0
    [[ "$*" != 'shell dumpsys user' ]] || details=1
    (( !details )) || printf 'Current user: %s\r\n' "$selected"
    primary=null generation=0 primary_kind=android.os.usertype.full.SYSTEM
    if (( !details )); then
      case "$FAULT" in
        owner_label|owner_renamed|owner_late) primary='Lab display label' ;;
      esac
      [[ $FAULT != owner_renamed || ! -f prepared ]] || primary='Different label'
      [[ $FAULT != owner_late || ! -f process_checked ]] || primary='Different label'
    else
      [[ $FAULT != owner_serial ]] || generation=12
      [[ $FAULT != owner_kind ]] || primary_kind=android.os.usertype.full.SECONDARY
      [[ $FAULT != owner_disagreement ]] || primary='Other stored label'
      [[ $FAULT != secondary_missing ]] || label=null
    fi
    printf 'Users:\r\n  UserInfo{0:%s:4c13}' "$primary"
    if (( details )); then
      printf ' serialNo=%s isPrimary=true\r\n    Type: %s\r\n' "$generation" "$primary_kind"
    else printf ' running\r\n'; fi
    if [[ $selected = 10 ]]; then
      printf '  UserInfo{10:%s:410}' "$label"
      if (( details )); then
        printf ' serialNo=%s isPrimary=false\r\n    Type: %s\r\n' "$serial" "$kind"
        [[ $FAULT != duplicate ]] || printf '  UserInfo{10:%s:410} serialNo=38\r\n' "$label"
      else printf ' running\r\n'; fi
    fi
    if [[ $FAULT = preexisting || ( $FAULT = extra && -f prepared ) ]]; then
      echo '  UserInfo{14:Other:400} running'
    fi
    (( !details )) || printf 'User types:\r\n  mBaseType: PROFILE\r\n' ;;
  "shell pm list packages -U --user $selected $PACKAGE")
    [[ ! -f prepared || $FAULT != package ]] || uid=1010126
    printf 'package:%s.raw uid:10453\r\npackage:%s uid:%s\r\n' "$PACKAGE" "$PACKAGE" "$uid" ;;
  "shell $scope id -u")
    [[ ! -f prepared || $FAULT != runas ]] || uid=10125
    printf '%s\r\n' "$uid" ;;
  "shell pidof $PACKAGE || "*)
    if [[ $FAULT = active ]]; then echo 42
    elif [[ $FAULT = exited && -f read_invite ]]; then echo inactive
    elif [[ -f running && ! -f stopped ]]; then
      if [[ $FAULT = multiple ]]; then echo '42 43'
      elif [[ $FAULT = pid && -f read_report ]]; then echo 55
      else echo 42; fi
    else echo inactive; fi ;;
  'shell ps -p 42 -o UID='|'shell ps -p 55 -o UID=')
    : >process_checked
    if [[ $FAULT = process || ( $FAULT = uid_at_stop && -f read_report ) ]]; then uid=10125; fi
    printf '   %s\r\n' "$uid" ;;
  "shell $scope sh -c "*) [[ $FAULT != stale ]] ;;
  "shell am start -W --user $selected -n "*)
    : >running
    printf 'Status: ok\r\nActivity: %s/dev.conest.conest.MainActivity\r\n' "$PACKAGE" ;;
  "shell $scope test -s files/conest-debug-report.json.invite") : >invite_test ;;
  "exec-out $scope cat files/conest-debug-report.json.invite") : >read_invite; echo fixture-invite ;;
  "shell $scope test -s files/conest-debug-report.json") : >report_test ;;
  "exec-out $scope cat files/conest-debug-report.json") : >read_report; echo fixture-report ;;
  "shell am force-stop --user $selected $PACKAGE") : >stopped ;;
  'reverse --no-rebind tcp:4242 tcp:4242') : >forwarded ;;
  'reverse --list') : >reverse_list; echo 'device tcp:4242 tcp:4242' ;;
  'reverse --remove tcp:4242') : >removed ;;
  *) echo unexpected >>trace; exit 97 ;;
esac
}
answer "$@"
"""


class SecondaryAndroidTest(unittest.TestCase):
    def run_lab(self, fault="", mode="1", receipt=RECEIPT, strict="1", gate="1",
                run_id="20261230T010203Z-1-2"):
        with tempfile.TemporaryDirectory(prefix="conest-sdk-fake-") as directory:
            root = Path(directory)
            for name in ("bash", "timeout", "python3", "head", "dirname", "sleep"):
                (root / name).symlink_to(shutil.which(name))
            for name, script in (("adb", ADB), ("owner", OWNER)):
                path = root / name
                path.write_text(script)
                path.chmod(0o700)
            env = dict(PATH=directory, ANDROID_SERIAL="fixture", PACKAGE=PACKAGE,
                       CONEST_LAB_ACCOUNT_HELPER=str(root / "owner"), SSHPASS="PRIVATE",
                       CONEST_LAB_GATE=gate, CONEST_LAB_RUN_ID=run_id,
                       EXISTING_ACCOUNTS_ONLY=strict, FAULT=fault, MODE=mode,
                       RECEIPT=receipt, NAME=NAME,
                       android_user="18", android_uid="1810125", android_generation="50")
            if mode != "default":
                env["CONEST_LAB_ANDROID_SECONDARY"] = mode
            result = subprocess.run(["/bin/bash", "-c", RUN, str(LAB)],
                                    cwd=root, env=env, timeout=12, capture_output=True, text=True)
            trace = (root / "trace").read_text() if (root / "trace").exists() else ""
            self.assertNotIn("unexpected", trace)
            self.assertNotIn("PRIVATE", result.stdout + result.stderr)
            self.assertNotIn(NAME, result.stdout + result.stderr)
            self.assertNotIn("display label", result.stdout + result.stderr)
            self.assertNotRegex(trace, r"pm (clear|grant|create-user|remove-user)|switch-user")
            self.assertEqual(trace.count("owner cleanup"), trace.count("owner prepare"))
            return result, trace

    def test_scoped_user_and_default_owner(self):
        for mode, user in (("default", "0"), ("0", "0"), ("1", "10")):
            with self.subTest(mode=mode):
                result, trace = self.run_lab(mode=mode)
                self.assertEqual(result.returncode, 0, (result.stderr, trace))
                before, after = trace.split("owner prepare\n")
                self.assertIn("get-current-user", before)
                self.assertIn(f"am start -W --user {user} ", after)
                self.assertIn(f"force-stop --user {user} ", after)
                self.assertIn("reverse --remove tcp:4242", after)
                self.assertTrue(after.endswith("owner cleanup\n"))
                scope = f"run-as {PACKAGE}" + (" --user 10" if user == "10" else "")
                for command in ("sh -c", "test -s", "cat"):
                    self.assertIn(f"{scope} {command}", after)
                if user == "10":
                    self.assertIn("ps -p 42 -o UID=", after)
                    self.assertNotIn("--user 0 ", after)
                    self.assertNotIn(f"run-as {PACKAGE} id", after)
                else:
                    self.assertNotIn("dumpsys", trace)

    def test_one_fresh_identity_call_per_target(self):
        result, trace = self.run_lab()
        self.assertEqual(result.returncode, 0, (result.stderr, trace))
        lines = trace.splitlines()
        serial = lines.count("get-serialno")
        batches = [x for x in lines if x.startswith("shell set -eu; u=$(am get-current-user)")]
        self.assertGreater(serial, 8)
        self.assertEqual(len(batches), serial)
        self.assertTrue(all(x.count("echo __conest_part__") == 3 for x in batches))
        self.assertFalse(any(x.startswith(("shell pm list", "shell dumpsys user")) for x in lines))
        self.assertEqual(sum(x.endswith(" id -u") for x in lines), serial)

    def test_identity_refuses_missing_or_extra_frames_and_remote_failure(self):
        for fault in ("omitted", "truncated", "extra_line", "failed"):
            with self.subTest(fault=fault):
                result, trace = self.run_lab(fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("owner prepare", trace)
                self.assertNotIn("run-as", trace)

    def test_real_identity_command_checks_each_android_exit(self):
        capture = function("strict_android_identity") + r"""
strict_adb() { [[ "$1" = shell && "$#" = 2 ]] || exit 91; echo "$2" >&3; return 1; }
strict_android_identity 3>&1
"""
        got = subprocess.run(["/bin/bash", "-c", capture], capture_output=True,
                             text=True, timeout=4, env=dict(PACKAGE=PACKAGE, android_user="10"))
        self.assertNotEqual(got.returncode, 0)
        self.assertTrue(got.stdout.startswith("set -eu; u=$(am get-current-user)"))
        fake = r"""
am() { echo "$FOREGROUND"; [[ "$FAIL" != am ]]; }
pm() { echo "$2"; [[ "$FAIL" != "$2" ]]; }
dumpsys() { echo dump; [[ "$FAIL" != dump ]]; }
"""
        for failure, current in (("", "10"), ("am", "10"), ("users", "10"),
                                 ("dump", "10"), ("packages", "10"), ("", "0")):
            with self.subTest(failure=failure, current=current):
                result = subprocess.run(["/bin/bash", "-c", fake + got.stdout],
                                        capture_output=True, text=True, timeout=4,
                                        env=dict(FOREGROUND=current, FAIL=failure))
                success = not failure and current == "10"
                self.assertEqual(result.returncode == 0, success)
                self.assertEqual("__conest_end__" in result.stdout, success)
                if current != "10" or failure == "am":
                    self.assertNotIn("users", result.stdout)

    def test_primary_display_label_can_differ_from_null_stored_name(self):
        result, trace = self.run_lab("owner_label")
        self.assertEqual(result.returncode, 0, (result.stderr, trace))
        self.assertIn("am start -W --user 10 ", trace)
        self.assertIn("force-stop --user 10 ", trace)
        self.assertTrue(trace.endswith("owner cleanup\n"))

    def test_secondary_requires_gate_and_sole_initial_owner(self):
        for settings in (dict(strict="0"), dict(gate="0"), dict(mode="10"),
                         dict(run_id=""), dict(fault="preexisting"), dict(fault="active"),
                         dict(fault="owner_serial"), dict(fault="owner_kind"),
                         dict(fault="owner_disagreement")):
            with self.subTest(settings=settings):
                result, trace = self.run_lab(**settings)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("owner prepare", trace)

    def test_completed_process_can_leave_a_report_without_a_stop(self):
        result, trace = self.run_lab("exited")
        self.assertEqual(result.returncode, 0, (result.stderr, trace))
        self.assertIn("cat files/conest-debug-report.json\n", trace)
        self.assertNotIn("force-stop", trace)
        self.assertIn("reverse --remove tcp:4242", trace)

    def test_only_a_complete_fresh_receipt_selects_a_user(self):
        for receipt in ("", "10\n", "10:1010125:38\n", RECEIPT * 2, "0" + RECEIPT,
                        RECEIPT.replace("1010125", "1010126"),
                        RECEIPT.replace(":38:", ":0:"), RECEIPT + "PRIVATE\n"):
            with self.subTest(receipt=receipt):
                result, trace = self.run_lab(receipt=receipt)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("owner cleanup", trace)
                self.assertNotIn("reverse --no-rebind", trace)
                self.assertNotIn("am start", trace)

    def test_changed_binding_blocks_preparation_or_launch(self):
        for fault in ("prepare", "device", "foreground", "reused", "replaced", "profile",
                      "duplicate", "extra", "package", "runas", "stage", "stale",
                      "owner_renamed", "secondary_missing"):
            with self.subTest(fault=fault):
                result, trace = self.run_lab(fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("owner cleanup", trace)
                self.assertNotIn("am start", trace)
                if fault not in ("stage", "stale"):
                    self.assertNotIn("reverse --no-rebind", trace)

    def test_lost_ownership_prevents_reads_stops_and_forward_removal(self):
        for fault in ("process", "multiple", "invite_probe", "invite", "report_probe",
                      "report", "stop", "uid_at_stop", "pid", "reverse", "owner_late"):
            with self.subTest(fault=fault):
                result, trace = self.run_lab(fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("am start -W --user 10", trace)
                self.assertTrue(trace.endswith("owner cleanup\n"))
                self.assertNotIn("reverse --remove", trace)
                if fault != "reverse":
                    self.assertNotIn("force-stop", trace)
                if fault in ("invite_probe", "report_probe", "owner_late"):
                    self.assertNotIn("timed out", result.stderr.lower())
                    file = "files/conest-debug-report.json"
                    if fault in ("invite_probe", "owner_late"):
                        file += ".invite"
                    self.assertNotIn(f"test -s {file}\n", trace)
                if fault in ("process", "multiple", "invite_probe", "invite"):
                    self.assertNotIn("exec-out", trace)
                if fault in ("report_probe", "report"):
                    self.assertNotIn("cat files/conest-debug-report.json\n", trace)


if __name__ == "__main__":
    unittest.main()

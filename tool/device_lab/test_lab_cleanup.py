"""Offline command-stub checks for the lab's actual EXIT handler."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import unittest
from unittest import mock


SOURCE = Path(__file__).with_name("lab.sh").read_text()
FUNCTIONS = SOURCE[SOURCE.index("cleanup_step() {"):SOURCE.index("# A protected run needs")]


class LabCleanupTest(unittest.TestCase):
    def run_cleanup(self, failure="", workload=0, body=None, unchanged=False):
        with tempfile.TemporaryDirectory(prefix="conest-cleanup-") as temporary:
            root = Path(temporary)
            trace = root / "trace"
            (root / ".energy-on").touch()
            energy = root / "energy.sh"
            energy.write_text("""#!/usr/bin/env bash
printf 'energy\n' >>"$TRACE_PATH"
[ "$FAIL_STAGE" != energy ] || exit 29
""")
            energy.chmod(0o700)
            fixture = root / "fixture.sh"
            fixture.write_text("""#!/usr/bin/env bash
set -euo pipefail
screen_timeout=1
screen_timeout2=2
stay_on=3
stay_on2=4
bluetooth2=0
ANDROID2=stub
ENERGY=1
tunnel_pid=stub
tunnel_ports=4242
out=$FIXTURE_ROOT
adb() {
  case "$*" in
    *'reverse --remove'*) stage=reverse ;;
    *screen_off_timeout*) stage=screen ;;
    *stay_on_while_plugged_in*) stage=stay ;;
    *bluetooth*) stage=bluetooth ;;
    *) stage=unexpected ;;
  esac
  if [[ "$*" == *'settings get'* ]]; then
    printf '%s_get\n' "$stage" >>"$TRACE_PATH"
    [ "$FAIL_STAGE" != "${stage}_get" ] || return 251
    if [ "$SETTINGS_MATCH" = 1 ]; then
      case "$*" in
        *'-s stub'*screen_off_timeout*) printf '2\r\n' ;;
        *screen_off_timeout*) printf '1\r\n' ;;
        *'-s stub'*stay_on_while_plugged_in*) printf '4\r\n' ;;
        *stay_on_while_plugged_in*) printf '3\r\n' ;;
      esac
    else
      printf 'changed\r\n'
    fi
    return 0
  fi
  printf '%s\n' "$stage" >>"$TRACE_PATH"
  printf 'SENSITIVE-COMMAND-OUTPUT\n' >&2
  [ "$FAIL_STAGE" != "$stage" ] || return 255
}
kill() {
  printf 'tunnel\n' >>"$TRACE_PATH"
  [ "$FAIL_STAGE" != tunnel ] || return 23
}
""" + FUNCTIONS + (body if body is not None else
                "trap cleanup_lab EXIT\nexit " + str(workload) + "\n"))
            environment = dict(PATH=os.environ["PATH"], TRACE_PATH=str(trace),
                               FIXTURE_ROOT=str(root), FAIL_STAGE=failure,
                               SETTINGS_MATCH="1" if unchanged else "0")
            result = subprocess.run(["bash", str(fixture)], env=environment,
                                    capture_output=True, text=True, timeout=5)
            return result, trace.read_text().splitlines() if trace.exists() else []

    def test_success_and_trap_registration(self):
        self.assertIn("trap cleanup_lab EXIT", SOURCE)
        self.assertEqual(SOURCE.count("trap cleanup_lab EXIT"), 1)
        result, calls = self.run_cleanup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["tunnel", "reverse", "reverse", "screen_get", "screen",
                                 "screen_get", "screen", "stay_get", "stay",
                                 "stay_get", "stay", "bluetooth", "energy"])
        self.assertNotIn("SENSITIVE", result.stderr)

    def test_strict_shutdown_binds_child_and_executable_to_one_handle(self):
        begin = SOURCE.index("import os, select, signal, sys")
        code = SOURCE[begin:SOURCE.index("\nPY\n", begin)]
        for case in ("done", "other-parent", "other-exe", "exited", "slow", "stuck"):
            parent = "987" if case == "other-parent" else "123"
            readers = [([], [], [])] if case in ("slow", "stuck") else []
            readers.append(([] if case == "stuck" else [9], [], []))
            with self.subTest(case=case), \
                    mock.patch("sys.argv", ["-", "456", "123", "test-binary"]), \
                    mock.patch("os.pidfd_open", return_value=9, create=True) as pin, \
                    mock.patch("builtins.open", mock.mock_open(read_data=f"PPid: {parent}\n")), \
                    mock.patch("os.path.samefile", return_value=case != "other-exe"), \
                    mock.patch("select.select", side_effect=readers), \
                    mock.patch("signal.pidfd_send_signal", create=True) as send:
                if case == "exited":
                    pin.side_effect = ProcessLookupError
                if case in ("other-parent", "other-exe", "stuck"):
                    with self.assertRaises(SystemExit):
                        exec(code, {})
                else:
                    exec(code, {})
                pin.assert_called_once_with(456)
                expected = []
                if case in ("done", "slow", "stuck"):
                    expected.append(mock.call(9, signal.SIGTERM))
                if case in ("slow", "stuck"):
                    expected.append(mock.call(9, signal.SIGKILL))
                self.assertEqual(send.call_args_list, expected)

    def test_strict_linux_cleanup_on_failure_precedes_private_restore(self):
        result, calls = self.run_cleanup(body=r"""
EXISTING_ACCOUNTS_ONLY=1 LINUX_BUNDLE=fixture linux_pid=123
ANDROID2= ENERGY=0 screen_timeout= screen_timeout2= stay_on= tunnel_pid= tunnel_ports=
cleanup_accounts=1 CONEST_LAB_ACCOUNT_HELPER=adapter
stop_strict_child() { echo "$*" >>"$TRACE_PATH"; return 7; }
adapter() { echo "$*" >>"$TRACE_PATH"; }
arm_lab_cleanup
exit 19
""")
        self.assertEqual(calls, ["123 fixture/conest", "cleanup"])
        self.assertEqual(result.returncode, 19)
        self.assertIn("stage=linux_app status=7", result.stderr)

    def test_strict_reverse_port_ownership(self):
        body = r"""
EXISTING_ACCOUNTS_ONLY=1
ANDROID2= ENERGY=0 screen_timeout= screen_timeout2= stay_on= tunnel_pid= tunnel_ports=
MATRIX_TUNNEL=8008 TUNNELS='8008 4242 5000'
strict_adb() {
  printf '%s\n' "$*" >>"$TRACE_PATH"
  case "$*" in
    'reverse --no-rebind tcp:8008 tcp:8008') return 0 ;;
    'reverse --no-rebind tcp:4242 tcp:4242') return 19 ;;
    'reverse --list')
      printf 'device tcp:4242 tcp:4242\r\n'
      case "$FAIL_STAGE" in
        different) printf 'device tcp:8008 tcp:5001\r\n' ;;
        ambiguous) printf 'device tcp:8008 tcp:8008\r\ndevice tcp:8008 tcp:5001\r\n' ;;
        malformed) printf 'tcp:8008 tcp:8008\r\n' ;;
        gone) ;;
        read) return 7 ;;
        *) printf 'device tcp:8008 tcp:8008\r\n' ;;
      esac ;;
    'reverse --remove tcp:8008') return 0 ;;
    *) return 44 ;;
  esac
}
arm_lab_cleanup
acquire_strict_tunnels
"""
        for failure in ("", "different", "ambiguous", "malformed", "gone", "read"):
            with self.subTest(failure=failure):
                result, calls = self.run_cleanup(failure, body=body)
                self.assertEqual(result.returncode, 19, result.stderr)
                expected = ["reverse --no-rebind tcp:8008 tcp:8008",
                            "reverse --no-rebind tcp:4242 tcp:4242", "reverse --list"]
                if not failure:
                    expected.append("reverse --remove tcp:8008")
                self.assertEqual(calls, expected)
                self.assertEqual("stage=android_reverse" in result.stderr,
                                 failure not in ("", "gone"))

    def test_strict_reverse_no_implicit_or_invalid_port(self):
        for ports in ("", "*", "0", "8008x", "0700", "65536", "22\n99"):
            with self.subTest(ports=ports):
                result, calls = self.run_cleanup(ports, body="""
MATRIX_TUNNEL= TUNNELS=$FAIL_STAGE tunnel_ports=
acquire_strict_tunnels
""")
                self.assertEqual(result.returncode, int(bool(ports)), result.stderr)
                self.assertEqual(calls, [])

    def test_each_failed_stage_keeps_later_cleanup_running(self):
        for stage, status in [("tunnel", 23), ("reverse", 255), ("screen", 255),
                              ("stay", 255), ("bluetooth", 255), ("energy", 29)]:
            with self.subTest(stage=stage):
                result, calls = self.run_cleanup(stage)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(len(calls), 13)
                self.assertEqual(calls[-1], "energy")
                self.assertIn("LAB_CLEANUP_FAILURE stage=", result.stderr)
                self.assertIn("status=" + str(status), result.stderr)
                self.assertNotIn("SENSITIVE", result.stderr)
                self.assertNotIn("stub", result.stderr)

    def test_unchanged_settings_skip_denied_writes(self):
        for failure in ("screen", "stay"):
            with self.subTest(failure=failure):
                result, calls = self.run_cleanup(failure, unchanged=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls, ["tunnel", "reverse", "reverse",
                                         "screen_get", "screen_get", "stay_get",
                                         "stay_get", "bluetooth", "energy"])
                self.assertNotIn("LAB_CLEANUP_FAILURE", result.stderr)

    def test_failed_setting_read_still_fails_and_continues_cleanup(self):
        for stage in ("screen_get", "stay_get"):
            with self.subTest(stage=stage):
                result, calls = self.run_cleanup(stage, unchanged=True)
                self.assertEqual(result.returncode, 251, result.stderr)
                self.assertEqual(calls[-1], "energy")
                self.assertNotIn("screen", calls)
                self.assertNotIn("stay", calls)
                self.assertIn("status=251", result.stderr)

    def test_original_workload_failure_wins(self):
        result, calls = self.run_cleanup("reverse", workload=42)
        self.assertEqual(result.returncode, 42)
        self.assertEqual(calls[-1], "energy")
        self.assertIn("stage=android_reverse status=255", result.stderr)

    def test_unguarded_function_failures_cannot_be_masked(self):
        for command, status in [("false", 1), ("exit 77", 77)]:
            with self.subTest(command=command):
                body = """
bad_cleanup() {
  printf 'entered\n' >>"$TRACE_PATH"
  COMMAND
  printf 'masked\n' >>"$TRACE_PATH"
}
set +e
cleanup_status=0
cleanup_step synthetic bad_cleanup
printf 'later\n' >>"$TRACE_PATH"
exit "$cleanup_status"
""".replace("COMMAND", command)
                result, calls = self.run_cleanup(body=body)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(calls, ["entered", "later"])
                self.assertIn("stage=synthetic status=" + str(status), result.stderr)


if __name__ == "__main__":
    unittest.main()

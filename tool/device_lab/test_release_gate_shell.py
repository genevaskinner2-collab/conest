"""Offline shell-level checks for release-gate lab status handling."""

import json
import os
import sys
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest


HERE = pathlib.Path(__file__).parent
sys.path.insert(0, str(HERE))
from test_call_evidence import call_reports  # noqa: E402


def burst_report(device, order):
    peers = sorted({"android", "linux", "windows"} - {device})
    owner = "windows" if order == "normal" else "android"
    reports = []
    steps = [dict(step="group", ok=True, result=order)] if device == owner else []
    for target in peers + ["lab-all"]:
        group = target == "lab-all"
        recipients = peers if group else [target]
        traces = [dict(mark="confirmed", senderReceiptMs=10, device=p, route="RECEIPT_ROUTE")
                  for p in recipients]
        sent = dict(outbound=True, state="delivered", traces=traces)
        if group:
            sent["recipients"] = dict.fromkeys(peers, "delivered")
        messages = [dict(sent, body=f"lab burst {i} from {device} to {target}")
                    for i in range(1, 21)]
        messages.append(dict(body="lab burst 1"))
        for size in (1, 10, 50):
            prefix = "burst group file" if group else "burst file"
            steps.append(dict(step=f"{prefix} {target} {size << 20}", ok=True))
        if group:
            reports.append(dict(group=target, groupId=order, messages=messages))
        else:
            messages.extend([dict(sent, file="lab-1048576.bin", bytes=1 << 20),
                             dict(file="lab-1048576.bin", available=True)])
            reports.append(dict(contact=target, deviceId=target, messages=messages))
    return dict(kind="burst", deviceId=device, build="BUILD_ID",
                onlyTransport="ROUTE_NAME", steps=steps, chats=reports)


class ReleaseGateShellTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="conest-release-gate-")
        self.root = pathlib.Path(self.temp.name)
        self.tools = self.root / "tool" / "device_lab"
        self.tools.mkdir(parents=True)
        shutil.copy2(HERE / "release_gate.sh", self.tools / "release_gate.sh")
        shutil.copy2(HERE / "lab_endpoint.py", self.tools / "lab_endpoint.py")
        shutil.copy2(HERE / "nightly_evidence.py", self.tools / "nightly_evidence.py")
        shutil.copy2(HERE / "gate.py", self.tools / "gate.py")
        shutil.copy2(HERE / "deadlines.py", self.tools / "deadlines.py")
        shutil.copy2(HERE / "call_evidence.py", self.tools / "call_evidence.py")
        labels = ["all-normal-burst", "all-reverse-burst", "all-normal-calls"] + [
            f"{route}-normal-burst" for route in
            ("conestRelay", "iroh", "nostr", "matrix", "deltaChat")]
        baseline = dict(devices=["android", "linux", "windows"], texts_out=180,
                        texts_confirmed=180, texts_in=9, files_in=6, files_complete=6,
                        failed_steps=[], missed_deadlines=[], frame_trouble=0)
        self.baseline = self.root / "gate-state" / "quick-last-pass.json"
        self.baseline.parent.mkdir()
        reference = dict.fromkeys(labels, baseline)
        reference["all-normal-calls"] = dict(baseline, texts_out=0, texts_confirmed=0,
                                             texts_in=0, files_in=0, files_complete=0)
        self.baseline.write_text(json.dumps(reference))
        self.original = self.baseline.read_bytes()
        for device, report in call_reports().items():
            for order in ["normal", "reverse"]:
                (self.root / f"{device}.{order}").write_text(json.dumps(burst_report(device, order)))
            report.update(build="candidate")
            (self.root / (device + ".calls")).write_text(json.dumps(report))
        lab = self.tools / "lab.sh"
        lab.write_text(
            """#!/usr/bin/env bash
set -eu
[[ "$CONEST_WINDOWS_TRIAL_PIN" == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" && "$CONEST_LAB_GATE" == 1 ]]
count=0
[ ! -f "$LAB_RUN_COUNT_FILE" ] || count=$(cat "$LAB_RUN_COUNT_FILE")
count=$((count + 1))
printf '%s' "$count" > "$LAB_RUN_COUNT_FILE"
run=$CONEST_LAB_RUN_ID
printf '%s\\n' "$run" >> "$LAB_RUN_COUNT_FILE.ids"
if [ "${SKIP_DIR:-}" = "$count" ]; then
  mkdir -p device-lab-reports/zzzz-unrelated
  exit 0
fi
mkdir -p "device-lab-reports/$run"
for device in android linux windows; do
  if [ -n "${SYNTHETIC_REPORTS:-}" ]; then
    cp "$HOME/$count-$device.json" "device-lab-reports/$run/$device.json"
    continue
  fi
  build=candidate
  [ "${WRONG_BUILD:-}" != "$count" ] || build=previous
  route=${ONLY:-}
  [ "${WRONG_ROUTE:-}" != "$count" ] || route=lan
  setup=
  selector=
  receipt=lanDirect
  case "$route" in
    conestRelay) receipt=conestRelay ;;
    iroh) receipt=irohDirect ;;
    nostr) receipt=nostrCarrier; setup='{"step":"carrier nostr","ok":true},' ;;
    matrix) receipt=matrixCarrier; setup='{"step":"matrix","ok":true,"result":"lab-'$device'"},' ;;
    deltaChat) receipt=emailCarrier; setup='{"step":"carrier email","ok":true},' ;;
  esac
  [ "${WRONG_RECEIPT:-}" != "$count" ] || receipt=lanDirect
  if [ -n "$route" ]; then
    selector='{"step":"only TransportKind.'$route'","ok":true,"result":"'$route'"},'
  fi
  sed "s/BUILD_ID/$build/g;s/ROUTE_NAME/$route/g;s/RECEIPT_ROUTE/$receipt/g" "$device.$ORDER" |
    sed 's/"steps": [[]/"steps": ['"$setup$selector"'/' > "device-lab-reports/$run/$device.json"
  if [ "$RUN" = "calls" ]; then
    cp "$device.calls" "device-lab-reports/$run/$device.json"
  fi
done
if [ "${INTERRUPT_RUN:-}" = "$count" ]; then
  case "$INTERRUPT_KIND" in
    cleanup) echo 'LAB_CLEANUP_FAILURE stage=private_accounts status=21' >&2 ;;
    truncated) printf 'unfinished\\0LAB_CLEANUP_FAILURE stage=linux_app' >&2 ;;
    missing) rm -f statuses.json ;;
    lostlog) rm -f gate-all-normal-burst.log ;;
    child) kill -TERM "$$" ;;
    parent) kill -TERM "$PPID" ;;
  esac
fi
[ "${FAIL_LAB_RUN:-}" != "$count" ] || exit 255
"""
        )
        lab.chmod(0o755)
        self.helper = self.root / "private adapter"
        self.helper.write_text(
            '#!/usr/bin/env bash\n'
            'echo SENSITIVE-FIXTURE-OUTPUT >&2\n'
            '[[ "$*" == preflight && -z "${MATRIX_PASSWORD+x}" ]] || exit 44\n'
            'echo preflight >> adapter-trace\n'
            'echo "${TRIAL_REPLY-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"\n'
            'exit "${PREFLIGHT_RESULT:-0}"\n')
        self.helper.chmod(0o700)

    def tearDown(self):
        self.temp.cleanup()

    def run_gate(self, mode="quick", **extra_env):
        env = {"PATH": os.environ["PATH"], "HOME": str(self.root),
               "MATRIX_PASSWORD": "LEGACY-NOT-FOR-CHILDREN",
               "CONEST_LAB_ACCOUNT_HELPER": str(self.helper), "CONEST_GATE_BUILD": "candidate"}
        env.update(
            GATE_DIR=str(self.root / "gate-state"),
            LINUX_BUNDLE=str(self.root / "linux"),
            LAB_RUN_COUNT_FILE=str(self.root / "lab-runs"),
            **extra_env,
        )
        return subprocess.run(
            ["bash", str(self.tools / "release_gate.sh"), mode],
            cwd=self.root,
            env=env,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_quick_and_full_plans_keep_answerers_until_calls_finish(self):
        # Capture the shell's plan and dispatch separately from the tests of
        # the real comparator below. No elapsed time or device is needed.
        (self.tools / "gate.py").write_text(
            "import json, pathlib, sys\n"
            "pathlib.Path(sys.argv[1]).write_text(json.dumps(sys.argv[3:]))\n")
        (self.tools / "lab.sh").write_text(
            '#!/usr/bin/env bash\n'
            '[[ $EXISTING_ACCOUNTS_ONLY == 1 && -z "${MATRIX_PASSWORD+x}" ]] || exit 21\n'
            'mkdir -p "device-lab-reports/$CONEST_LAB_RUN_ID"\n'
            'echo "${ONLY:-all}-$ORDER-$RUN $LINGER $WAIT $FRESH" >> dispatch\n')
        for mode, count, ordinary, wait in (("quick", 8, 180, 20), ("full", 30, 180, 20),
                                             ("quick", 8, 700, 20), ("full", 30, 180, 600)):
            with self.subTest(mode=mode, linger=ordinary):
                dispatch = self.root / "dispatch"
                dispatch.write_text("")
                result = self.run_gate(mode, LINGER=str(ordinary), WAIT=str(wait))
                self.assertEqual(result.returncode, 0, result.stderr)
                labels = json.loads((self.root / "preflight").read_text())
                qualify = json.loads((self.root / "qualify").read_text())[1:]
                self.assertEqual(len(set(labels)), count)
                self.assertEqual("--budgets" in qualify, mode == "full")
                self.assertEqual([arg.partition("=")[0] for arg in qualify if "=" in arg], labels)
                calls = ["all-normal-calls"] + (["all-reverse-calls"] if mode == "full" else [])
                self.assertEqual([label for label in labels if label.endswith("-calls")], calls)
                expected = []
                for label in labels:
                    seconds = max(600, ordinary, 300 + 2 * wait) if label in calls else ordinary
                    if label.startswith("deltaChat-"):
                        seconds = max(600, ordinary)
                    expected.append(f"{label} {seconds} {wait} 1")
                self.assertEqual(dispatch.read_text().splitlines(), expected)

    def test_numeric_wait_validation_precedes_adapter_or_dispatch(self):
        for env in (dict(WAIT='601'), dict(WAIT='1+2'), dict(LINGER='3601'), dict(LINGER='-2'),
                    dict(DEADLINE='319'), dict(DEADLINE='2639', WAIT='600')):
            with self.subTest(env=env):
                result = self.run_gate(**env)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.root / "adapter-trace").exists())
                self.assertFalse((self.root / "lab-runs").exists())

    def test_ignores_newest_directory_and_requires_the_reserved_scenario(self):
        result = self.run_gate(SKIP_DIR='3')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("conestRelay-normal-burst: no reports", result.stdout)
        self.assertEqual(self.baseline.read_bytes(), self.original)
        ids = (self.root / 'lab-runs.ids').read_text().splitlines()
        self.assertEqual(len(set(ids)), 8)
        self.assertTrue(all(re.fullmatch(r'\d{8}T\d{6}Z-\d+-\d+', i) for i in ids))

    def test_invalid_settings_rejected_before_lab_operations(self):
        for endpoint in ("https://u:PRIVATE@lab.invalid", "https://lab.invalid/?PRIVATE",
                         "https://[::1]other", "https://bad_.invalid", "https://lab.invalid/sub",
                         "http://192.0.2.2:8008", "https://lab.invalid/#PRIVATE",
                         "https://lab.invalid:65536", "http://localhost:0", "http://localhost:",
                         "https://lab.invalid/\t", "https://lab.invalid\\@x", "https:////x"):
            with self.subTest(endpoint=endpoint):
                result = self.run_gate(MATRIX_URL=endpoint)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("PRIVATE", result.stdout + result.stderr)
                self.assertFalse((self.root / "adapter-trace").exists())
                self.assertFalse((self.root / "lab-runs").exists())
        for port in ("0", "08008", "65536", "8008 8009"):
            with self.subTest(port=port):
                result = self.run_gate(MATRIX_TUNNEL=port)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.root / "adapter-trace").exists())
                self.assertFalse((self.root / "lab-runs").exists())

    def test_adapter_must_bind_the_same_trial_before_dispatch(self):
        for reply in ("", "b"*63, "G"*64, "a"*64 + "\nEXTRA"):
            with self.subTest(reply=reply):
                result = self.run_gate(TRIAL_REPLY=reply)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("EXTRA", result.stdout + result.stderr)
                self.assertFalse((self.root / "lab-runs").exists())
        result = self.run_gate(CONEST_WINDOWS_TRIAL_PIN="b"*64)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "lab-runs").exists())
        result = self.run_gate(MATRIX_URL="http://localhost:8008", MATRIX_TUNNEL="8008")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_or_unapproved_adapter_never_dispatches(self):
        symlink = self.root / "alias"
        symlink.symlink_to(self.helper)
        for path in ["", self.helper.name, str(symlink), str(self.root),
                     str(self.root / "absent"), str(self.helper)]:
            with self.subTest(path=path):
                result = self.run_gate(CONEST_LAB_ACCOUNT_HELPER=path,
                                       PREFLIGHT_RESULT="20")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("CONEST_LAB_ACCOUNT_HELPER", result.stderr)
                self.assertNotIn("SENSITIVE", result.stdout + result.stderr)
                self.assertFalse((self.root / "lab-runs").exists())
                self.assertFalse((self.root / "device-lab-reports").exists())
                self.assertEqual(self.baseline.read_bytes(), self.original)
        self.assertEqual((self.root / "adapter-trace").read_text(), "preflight\n")
        self.helper.chmod(0o600)
        self.assertNotEqual(self.run_gate().returncode, 0)
        self.assertFalse((self.root / "lab-runs").exists())

    def test_missing_comparator_stops_before_touching_devices(self):
        prior = json.loads(self.original)
        del prior["iroh-normal-burst"]
        self.baseline.write_text(json.dumps(prior))
        result = self.run_gate()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "lab-runs").exists())
        self.assertFalse((self.root / "adapter-trace").exists())
        self.assertEqual(json.loads(self.baseline.read_text()), prior)

    def test_missing_baseline_stops_before_touching_devices(self):
        self.baseline.unlink()
        self.assertNotEqual(self.run_gate().returncode, 0)
        self.assertFalse((self.root / "lab-runs").exists())
        self.assertFalse(self.baseline.exists())

    def test_mixed_build_cannot_replace_baseline(self):
        self.assertNotEqual(self.run_gate(WRONG_BUILD="3").returncode, 0)
        self.assertEqual(self.baseline.read_bytes(), self.original)

    def test_wrong_route_cannot_replace_baseline(self):
        self.assertNotEqual(self.run_gate(WRONG_ROUTE="3").returncode, 0)
        self.assertEqual(self.baseline.read_bytes(), self.original)

    def test_correct_selector_with_lan_receipts_cannot_promote_iroh(self):
        result = self.run_gate(WRONG_RECEIPT="4")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("different route", result.stderr)
        self.assertEqual(self.baseline.read_bytes(), self.original)

    def trial(self, folder, **options):
        from test_nightly_evidence import BUILD, audit, scenario

        for i, label in enumerate(audit.LABELS):
            for name, row in scenario(label, i).items():
                (self.root / f"{i+1}-{name}.json").write_text(json.dumps(row))
        return self.run_gate(CONEST_GATE_BUILD=BUILD, CONEST_GATE_EVIDENCE_DIR=str(folder),
                             SYNTHETIC_REPORTS="1", DEADLINE="900", **options)

    def test_quick_evidence_preserves_the_comparator_and_binds_every_run(self):
        from test_nightly_evidence import BUILD, audit

        folder = self.root / "trial"
        result = self.trial(folder)
        self.assertEqual(self.baseline.read_bytes(), self.original)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(list(self.baseline.parent.iterdir()), [self.baseline])
        self.assertEqual((folder / "baseline.json").read_bytes(), self.original)
        self.assertEqual(folder.stat().st_mode & 0o077, 0)
        statuses = json.loads((folder / "statuses.json").read_bytes())
        self.assertEqual(tuple(statuses), audit.LABELS)
        ids = (self.root / "lab-runs.ids").read_text().splitlines()
        self.assertEqual(len(ids), 8)
        for label, run in zip(audit.LABELS, ids):
            self.assertEqual(statuses[label], dict(exitCode=0, deadlineSeconds=900,
                                                   run=run, build=BUILD))
            self.assertTrue((folder / "device-lab-reports" / run / "android.json").is_file())
        report = json.loads((folder / "observations.json").read_bytes())
        self.assertTrue(report["observationsPassed"])
        self.assertFalse(report["releaseQualified"])
        self.assertEqual(report["quickComparison"], "checked")
        paths = [f"{label}={folder}/device-lab-reports/{run}" for label, run in zip(audit.LABELS, ids)]
        for replacement in [0, dict(statuses[audit.LABELS[0]], run=ids[1]),
                            dict(statuses[audit.LABELS[0]], build=BUILD.replace("412", "413"))]:
            with self.assertRaises(ValueError):
                audit.audit(BUILD, paths, statuses={**statuses, audit.LABELS[0]: replacement})
        # A fresh audit uses the original pinned comparator even after the
        # active gate baseline has changed. Reject replacement in the trial.
        self.baseline.write_bytes(self.original + b"\n")
        observed = audit.audit(BUILD, paths, statuses=statuses)
        self.assertEqual(observed, report)
        (folder / "baseline.json").write_bytes(self.baseline.read_bytes())
        with self.assertRaises(ValueError):
            audit.audit(BUILD, paths, statuses=statuses, baseline=folder / "baseline.json")

    def test_final_cleanup_failure_survives_offline_reaudit(self):
        from test_nightly_evidence import BUILD, audit

        folder = self.root / "stopped"
        result = self.trial(folder, INTERRUPT_RUN="8", INTERRUPT_KIND="truncated")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((folder / "observations.json").exists())
        statuses = json.loads((folder / "statuses.json").read_bytes())
        paths = [f"{label}={folder}/device-lab-reports/{row['run']}" for label, row in statuses.items()]
        observed = audit.audit(BUILD, paths, statuses=statuses, baseline=folder / "baseline.json")
        last = observed["scenarios"][audit.LABELS[-1]]
        self.assertFalse(observed["observationsPassed"])
        self.assertEqual(last["exitCode"], 0)
        self.assertEqual(last["runner"], "cleanup unverified")
        self.assertEqual(self.baseline.read_bytes(), self.original)
        # A detached list of exit codes cannot replace the trial journal.
        with self.assertRaises(ValueError):
            audit.audit(BUILD, paths, statuses=dict.fromkeys(audit.LABELS, 0))
        statuses[audit.LABELS[-1]].pop("stop")
        with self.assertRaises(ValueError):
            audit.audit(BUILD, paths, statuses=statuses)

    def test_quick_evidence_retains_nonzero_exits_and_missing_reports(self):
        folder = self.root / "failed"
        result = self.trial(folder, FAIL_LAB_RUN="1", SKIP_DIR="3")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.baseline.read_bytes(), self.original)
        statuses = json.loads((folder / "statuses.json").read_bytes())
        self.assertEqual(len(statuses), 8)
        self.assertEqual(statuses["all-normal-burst"]["exitCode"], 255)
        self.assertEqual(statuses["conestRelay-normal-burst"]["exitCode"], 0)
        report = json.loads((folder / "observations.json").read_bytes())
        self.assertFalse(report["observationsPassed"])
        self.assertIn("unverified", report["scenarios"]["conestRelay-normal-burst"])

    def test_evidence_requires_a_fresh_directory_pinned_build_and_quick_plan(self):
        from test_nightly_evidence import BUILD

        for mode, build, folder in (("quick", BUILD, ""), ("quick", BUILD, "relative"),
                                    ("quick", BUILD, self.root), ("quick", "", self.root / "absent"),
                                    ("quick", BUILD[:-1], self.root / "invalid"),
                                    ("full", BUILD, self.root / "full")):
            with self.subTest(mode=mode, folder=folder):
                result = self.run_gate(mode, CONEST_GATE_BUILD=build, CONEST_GATE_EVIDENCE_DIR=str(folder))
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.root / "lab-runs").exists())
                self.assertEqual(self.baseline.read_bytes(), self.original)

    def test_trial_stops_on_cleanup_failure_or_signal_and_retains_exit(self):
        from test_nightly_evidence import audit

        for kind, code in (("cleanup", 255), ("truncated", 0), ("child", 143), ("parent", 0)):
            with self.subTest(kind=kind):
                folder = self.root / kind
                (self.root / "lab-runs").write_text("0")
                result = self.trial(folder, INTERRUPT_RUN="2", INTERRUPT_KIND=kind,
                                    FAIL_LAB_RUN="2" if code == 255 else "")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual((self.root / "lab-runs").read_text(), "2")
                self.assertEqual(self.baseline.read_bytes(), self.original)
                self.assertEqual((folder / "baseline.json").read_bytes(), self.original)
                statuses = json.loads((folder / "statuses.json").read_bytes())
                self.assertEqual(tuple(statuses), audit.LABELS[:2])
                self.assertEqual(statuses[audit.LABELS[1]]["exitCode"], code)
                self.assertEqual(statuses[audit.LABELS[1]]["stop"],
                                 "interrupted" if kind in ("child", "parent") else "cleanup unverified")
                self.assertFalse((folder / "observations.json").exists())
                self.assertTrue((folder / "gate-all-reverse-burst.log").is_file())

    def test_missing_status_or_log_stops_further_dispatch(self):
        for kind in ("missing", "lostlog"):
            with self.subTest(kind=kind):
                folder = self.root / kind
                (self.root / "lab-runs").write_text("0")
                result = self.trial(folder, INTERRUPT_RUN="1", INTERRUPT_KIND=kind)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual((self.root / "lab-runs").read_text(), "1")
                self.assertEqual(self.baseline.read_bytes(), self.original)
                self.assertFalse((folder / "observations.json").exists())

    def test_cleanup_failure_blocks_promotion_even_after_last_report(self):
        result = self.run_gate(INTERRUPT_RUN="8", INTERRUPT_KIND="cleanup")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.root / "lab-runs").read_text(), "8")
        self.assertEqual(self.baseline.read_bytes(), self.original)
        self.assertEqual(list(self.baseline.parent.iterdir()), [self.baseline])

    def test_empty_device_cannot_replace_baseline(self):
        prior = json.loads(self.original)
        for label, row in prior.items():
            if label.endswith("-burst"):
                row.update(texts_out=2, texts_confirmed=2, texts_in=2, files_complete=2)
        self.baseline.write_text(json.dumps(prior))
        self.change_burst(lambda report: report.update(chats=[]))
        self.assertNotEqual(self.run_gate().returncode, 0)
        self.assertEqual(json.loads(self.baseline.read_text()), prior)

    def change_burst(self, edit):
        path = self.root / "android.normal"
        report = json.loads(path.read_text())
        edit(report)
        path.write_text(json.dumps(report))

    def test_partial_burst_cannot_replace_baseline(self):
        self.change_burst(lambda r: r["chats"][0]["messages"].pop(0))
        self.assertNotEqual(self.run_gate().returncode, 0)
        self.assertEqual(self.baseline.read_bytes(), self.original)

    def test_repeated_normal_does_not_count_as_reverse(self):
        for device in call_reports():
            shutil.copyfile(self.root / f"{device}.normal", self.root / f"{device}.reverse")
        self.assertNotEqual(self.run_gate().returncode, 0)
        self.assertEqual(self.baseline.read_bytes(), self.original)

    def test_reverse_calls_cannot_replace_normal_baseline(self):
        for device, report in call_reports("reverse").items():
            report.update(build="candidate")
            (self.root / (device + ".calls")).write_text(json.dumps(report))
        result = self.run_gate()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("all-normal-calls: missing or incorrect group owner", result.stderr)
        self.assertEqual(self.baseline.read_bytes(), self.original)
        self.assertEqual(list(self.baseline.parent.glob("quick-*.json")), [self.baseline])

    def test_different_group_cannot_replace_baseline(self):
        self.change_burst(lambda r: r["chats"][-1].update(groupId="unrelated"))
        self.assertNotEqual(self.run_gate().returncode, 0)
        self.assertEqual(self.baseline.read_bytes(), self.original)

    def test_missing_large_file_attempt_cannot_replace_baseline(self):
        self.change_burst(lambda r: r["steps"].pop())
        self.assertNotEqual(self.run_gate().returncode, 0)
        self.assertEqual(self.baseline.read_bytes(), self.original)

    def test_records_baseline_when_every_lab_run_succeeds(self):
        result = self.run_gate()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "lab-runs").read_text(), "8")
        self.assertNotEqual(self.baseline.read_bytes(), self.original)
        self.assertEqual(len(json.loads(self.baseline.read_text())), 8)
        self.assertIn("gate passed", result.stdout)
        archive, = [p for p in self.baseline.parent.glob("quick-*.json")
                    if p != self.baseline]
        self.assertEqual(self.baseline.read_bytes(), archive.read_bytes())
        self.assertEqual({row["build"] for row in json.loads(self.baseline.read_text()).values()},
                         {"candidate"})

    def test_nonzero_after_complete_reports_is_visible_and_does_not_record(self):
        result = self.run_gate(FAIL_LAB_RUN="1")

        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "lab-runs").read_text(), "8")
        reports = self.root / "device-lab-reports" / (self.root / 'lab-runs.ids').read_text().splitlines()[0]
        self.assertTrue(all((reports / f"{device}.json").is_file()
                            for device in ("android", "linux", "windows")))
        self.assertIn("all-normal-burst: lab.sh exited 255", result.stderr)
        self.assertIn("reports retained", result.stderr)
        self.assertIn("no baseline recorded", result.stderr)
        self.assertEqual(self.baseline.read_bytes(), self.original)


if __name__ == "__main__":
    unittest.main()

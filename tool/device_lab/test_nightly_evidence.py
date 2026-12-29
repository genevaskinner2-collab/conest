"""Synthetic reports for the nonpromoting quick evidence audit."""
from contextlib import redirect_stdout, redirect_stderr
from datetime import datetime, timedelta, timezone
from io import StringIO
import json
from pathlib import Path
import tempfile
import unittest

if __package__:
    from . import nightly_evidence as audit
    from .test_call_evidence import call_reports
    from .test_release_gate_shell import burst_report
else:
    import nightly_evidence as audit
    from test_call_evidence import call_reports
    from test_release_gate_shell import burst_report


BUILD = "debug-412-" + "a" * 40 + "@" + "a" * 40
DEVICES = audit.gate.DEVICES


def fresh(value, number):
    if isinstance(value, dict):
        return {fresh(k, number): fresh(v, number) for k, v in value.items()}
    if isinstance(value, list):
        return [fresh(v, number) for v in value]
    return f"device-{number}-{value}" if value in DEVICES else value


def scenario(label, number):
    route, order, kind = label.split('-')
    sequence = DEVICES if order == "normal" else DEVICES[::-1]
    fixtures = (call_reports() if kind == "calls" else
                {d: burst_report(d, order) for d in DEVICES})
    start = datetime(2026, 12, 1, tzinfo=timezone.utc) + timedelta(hours=number)
    reports = {}
    for index, device in enumerate(sequence):
        row = reports[device] = fresh(fixtures[device], number)
        row.update(build=BUILD, name=f"lab-{device}", onlyTransport=None if route == "all" else route,
                   pairedAfterInviteMs={f"lab-{i+1}": 100 for i in range(index)},
                   startedAt=start.isoformat(), finishedAt=(start + timedelta(minutes=6)).isoformat())
        steps = [dict(step="identity", ok=True, result=row["deviceId"]), dict(step="invite", ok=True)]
        if route != "all":
            setup = {"nostr": "carrier nostr", "matrix": "matrix", "deltaChat": "carrier email"}
            if route in setup:
                steps.append(dict(step=setup[route], ok=True, result=row['name']))
            steps.append(dict(step=f"only TransportKind.{route}", ok=True, result=route))
        steps.extend(dict(step=f"accept-invite-{i}", ok=True) for i in range(index))
        if index < 2 and kind == "burst":
            steps.append(dict(step="joined lab-all", ok=True))
        row['steps'][:0] = steps
        for chat in row["chats"]:
            for message in chat["messages"]:
                for trace in message.get("traces", []):
                    trace["route"] = sorted(audit.ROUTES.get(route, {"lanDirect"}))[0]
        row["performance"] = dict(
            frames=dict(frames=120, sampledFrames=120, slow=0, slowShare=0.0, buildP50Ms=2,
                        buildP95Ms=10, buildRunMaxMs=12, rasterP50Ms=1, rasterP95Ms=6, rasterRunMaxMs=7),
            handling=dict(count=56, p50Ms=10, p95Ms=24, maxMs=40),
            frameCapture=dict(mode='profile', bindingAvailable=True, registered=True,
                              timingBatches=4, dispatcherListenerChanged=False,
                              current=dict(dispatcherListener=True, hasRenderView=True,
                                           firstFrameRasterized=True)))
    return reports


class NightlyEvidenceTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.paths, self.rows = [], {}
        self.statuses = dict.fromkeys(audit.LABELS, 0)
        for index, label in enumerate(audit.LABELS):
            folder = self.root / str(index)
            folder.mkdir()
            self.paths.append(f"{label}={folder}")
            for name, row in scenario(label, index).items():
                path = folder / f"{name}.json"
                self.rows[index, name] = (path, row)
                path.write_text(json.dumps(row))

    def change(self, index, name, mutate):
        path, row = self.rows[index, name]
        altered = json.loads(json.dumps(row))
        mutate(altered)
        path.write_text(json.dumps(altered))

    def observe(self, **options):
        return audit.audit(BUILD, self.paths, statuses=self.statuses, **options)

    def test_exact_inputs_pass_only_measured_observations(self):
        statuses = self.root / 'codes'
        statuses.write_text(json.dumps(self.statuses))
        before = {p: p.read_bytes() for p in self.root.rglob('*') if p.is_file()}
        output = StringIO()
        with redirect_stdout(output):
            code = audit.main([BUILD, '--statuses', str(statuses), *self.paths])
        self.assertEqual(code, 0, output.getvalue()[:1000])
        result = json.loads(output.getvalue())
        self.assertFalse(result['releaseQualified'])
        self.assertEqual(result['quickComparison'], 'UNVERIFIED')
        self.assertEqual(tuple(result['scenarios']), audit.LABELS)
        for row in result['scenarios'].values():
            self.assertEqual(row['deadlineSeconds'], 2700)
            for device in DEVICES:
                self.assertEqual(row['devices'][device]['handling_count'], 56)
                self.assertEqual(row['devices'][device]['frames'], 120)
                self.assertIn("Idle CPU: UNVERIFIED", row['devices'][device]['supplementary'])
        self.assertEqual(before, {p: p.read_bytes() for p in self.root.rglob('*') if p.is_file()})

    def test_invalid_or_unordered_plans_and_partial_statuses_fail(self):
        for paths in (self.paths[:-1], self.paths[::-1], self.paths + self.paths[-1:]):
            with self.assertRaises(ValueError):
                audit.audit(BUILD, paths, statuses=self.statuses)
        for code in (False, 0.0, -1, 257, {"exitCode": 0, "deadlineSeconds": 0}):
            with self.assertRaises(ValueError):
                audit.audit(BUILD, self.paths, statuses=dict(self.statuses, **{audit.LABELS[0]: code}))
        for invalid in ("debug-412", BUILD[:-1] + "b"):
            with self.assertRaises(ValueError):
                audit.audit(invalid, self.paths)
        self.assertFalse(audit.audit(BUILD, self.paths)['observationsPassed'])
        self.statuses[audit.LABELS[3]] = 124
        self.assertFalse(self.observe()['observationsPassed'])
        del self.statuses[audit.LABELS[3]]
        with self.assertRaises(ValueError):
            self.observe()

    def test_roles_route_deadline_identity_and_calls_cannot_be_substituted(self):
        cases = [
            (0, "android", lambda r: r.update(build=BUILD[:-1] + "b")),
            (0, "windows", lambda r: r.update(name="lab-linux")),
            (1, "android", lambda r: r["steps"].pop(2)),
            (2, "android", lambda r: r.update(onlyTransport="iroh")),
            (3, "android", lambda r: r["chats"][0]["messages"][0]["traces"][0].update(route="lanDirect")),
            (4, "windows", lambda r: r.update(deadlineReached=True)),
            (4, "linux", lambda r: r.update(pairedAfterInviteMs={})),
            (5, "android", lambda r: r.update(startedAt="not-a-time")),
            (6, "android", lambda r: r.update(phase="old")),
            (7, "android", lambda r: r["calls"][0]["stats"].update(sent=0)),
            (7, "windows", lambda r: r["timings"][0].update(groupId="unrelated")),
        ]
        for n, device, change in cases:
            with self.subTest(n=n, device=device):
                self.change(n, device, change)
                self.assertFalse(self.observe()['observationsPassed'])
                path, original = self.rows[n, device]
                path.write_text(json.dumps(original))

    def test_per_run_deadline_and_quick_transport_limits(self):
        self.statuses[audit.LABELS[0]] = dict(exitCode=0, deadlineSeconds=359)
        self.assertFalse(self.observe()['observationsPassed'])
        self.statuses[audit.LABELS[0]]["deadlineSeconds"] = 360
        self.assertTrue(self.observe()['observationsPassed'])
        self.change(3, "linux", lambda r: r.update(pairedAfterInviteMs={"lab-1": 15001}))
        self.assertGreater(self.observe()['scenarios'][audit.LABELS[3]]["missedDeadlines"], 0)

    def test_partial_group_receipts_and_reused_identities_fail(self):
        def partial(row):
            message = row['chats'][-1]['messages'][0]
            peer = message['traces'].pop()['device']
            del message['recipients'][peer]
        self.change(3, 'linux', partial)
        for participant in DEVICES:
            path, original = self.rows[1, participant]
            path.write_text(json.dumps(original).replace('device-1-android', 'device-0-android'))
        result = self.observe()
        self.assertFalse(result['observationsPassed'])
        self.assertIn("identity reused", result["scenarios"][audit.LABELS[1]]["unverified"])
        self.assertIn("burst receipt", result["scenarios"][audit.LABELS[3]]["unverified"])

    def test_optional_idle_interval_is_outside_workload_deadline(self):
        self.statuses[audit.LABELS[0]] = dict(exitCode=0, deadlineSeconds=350)

        def idle(row):
            start = datetime.fromisoformat(row['startedAt'])
            row['idle'] = {'from': (start + timedelta(seconds=350)).isoformat(), 'seconds': 10}
            row['performance']['idleCpu'] = {'elapsedUs': 10000000, 'processUs': 1000}
            row['performance']['dartEntryToFirstRasterNotificationUs'] = 405000

        for device in DEVICES:
            self.change(0, device, idle)
        result = self.observe()
        self.assertTrue(result['observationsPassed'])
        measured = result['scenarios'][audit.LABELS[0]]['devices']['windows']['supplementary']
        self.assertIn("405.000 ms", measured)
        self.assertIn("0.010% of one core", measured)
        self.assertFalse(result['releaseQualified'])

    def test_unverified_samples_and_real_overruns_are_distinct(self):
        for part, changes in (("frameCapture", dict(mode="debug")), ("frames", dict(frames=0)),
                              ("frames", dict(sampledFrames=100)), ("handling", dict(count=0))):
            self.change(1, "windows", lambda r: r['performance'][part].update(changes))
            row = self.observe()['scenarios'][audit.LABELS[1]]
            self.assertIn('unverified', row['devices']['windows'])
            self.assertFalse(row['budgetMisses'])
        self.change(1, 'windows', lambda r: r['performance']['handling'].update(p95Ms=51, maxMs=60))
        result = self.observe()
        self.assertFalse(result['observationsPassed'])
        self.assertTrue(result['scenarios'][audit.LABELS[1]]['budgetMisses'])

    def test_comparison_uses_quick_rules_and_never_promotes_or_leaks_details(self):
        baseline = self.root / 'baseline'
        rows = {label: audit.gate.metrics(self.root / str(i)) for i, label in enumerate(audit.LABELS)}
        rows[audit.LABELS[0]]['texts_in'] *= 2
        baseline.write_text(json.dumps(rows))
        original = baseline.read_bytes()
        result = self.observe(baseline=baseline)
        self.assertFalse(result['observationsPassed'])
        self.assertEqual(result['scenarios'][audit.LABELS[0]]['quickRegressions'], 1)
        self.assertEqual(baseline.read_bytes(), original)
        self.change(1, "android", lambda r: r['steps'].append(dict(step="SENSITIVE", ok=False)))
        self.assertNotIn("SENSITIVE", json.dumps(self.observe(baseline=baseline)))
        with redirect_stderr(StringIO()):
            self.assertEqual(audit.main(["bad", *self.paths]), 2)


if __name__ == "__main__":
    unittest.main()

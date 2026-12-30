"""Tests for gate.py:  python3 -m unittest tool/device_lab/test_gate.py"""
import contextlib
import io
import json
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import gate  # noqa: E402


def text(outbound=True, state="delivered"):
    return {"outbound": outbound, "body": "lab burst 1", "file": None,
            "state": state, "traces": []}


def file(available=True):
    return {"outbound": False, "body": "", "file": "lab-1048576.bin",
            "available": available, "state": "delivered", "traces": []}


def report(messages=(), steps=(), trouble=None, perf=None):
    calls = []
    if trouble is not None:
        calls.append({"groupCall": "g", "frames": {"trouble": trouble}})
    out = {"chats": [{"contact": "x", "messages": list(messages)}],
           "steps": list(steps), "calls": calls}
    if perf is not None:
        out["performance"] = perf
    return out


def perf(frames=1000, slow_share=0.0, p95=8.0, handling=10.0):
    return {"frames": {"frames": frames, "slowShare": slow_share,
                       "buildP95Ms": p95, "rasterP95Ms": p95 / 2},
            "handling": {"count": 50, "p95Ms": handling}}


class GateTest(unittest.TestCase):
    def test_burst_receipts_belong_to_each_expected_peer_and_dedicated_route(self):
        from test_nightly_evidence import BUILD, scenario

        for label in ("all-normal-burst", "all-reverse-burst", "conestRelay-normal-burst",
                      "iroh-normal-burst", "nostr-normal-burst", "matrix-normal-burst",
                      "deltaChat-normal-burst"):
            with self.subTest(label=label):
                reports = scenario(label, 0)
                self.assertEqual(gate._validate_reports(label, reports, BUILD), BUILD)
                message = reports["linux"]["chats"][-1]["messages"][0]
                message["traces"].pop()
                with self.assertRaisesRegex(SystemExit, "burst receipt"):
                    gate._validate_reports(label, reports, BUILD)
                reports = scenario(label, 1)
                message = reports["linux"]["chats"][-1]["messages"][0]
                message["recipients"].pop(next(iter(message["recipients"])))
                with self.assertRaisesRegex(SystemExit, "burst receipt"):
                    gate._validate_reports(label, reports, BUILD)
                if label.startswith("all-"):
                    continue
                reports = scenario(label, 2)
                traces = reports["android"]["chats"][0]["messages"][0]["traces"]
                traces.append(dict(traces[0], route="lanDirect", senderReceiptMs=999))
                with self.assertRaisesRegex(SystemExit, "different route"):
                    gate._validate_reports(label, reports, BUILD)
        reports = scenario("all-normal-burst", 0)
        reports["android"]["chats"][0]["messages"][0].update(file="lab-1048576.bin")
        with self.assertRaisesRegex(SystemExit, "incomplete or duplicate burst"):
            gate._validate_reports("all-normal-burst", reports, BUILD)

    def run_folder(self, **reports):
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(lambda: [p.unlink() for p in folder.glob("*")]
                        and folder.rmdir())
        for name, content in reports.items():
            (folder / f"{name}.json").write_text(json.dumps(content))
        return gate.metrics(folder)

    def three(self, **each):
        return self.run_folder(android=report(**each), linux=report(**each),
                               windows=report(**each))

    def test_a_run_like_the_last_passes(self):
        base = self.three(messages=[text()] * 10 + [file()])
        now = self.three(messages=[text()] * 10 + [file()])
        self.assertEqual(gate.regressions(now, base), [])

    def test_a_missing_device_fails_even_without_a_baseline(self):
        now = self.run_folder(android=report(), linux=report())
        self.assertEqual(gate.regressions(now, None), ["no report from windows"])

    def test_fewer_confirmed_texts_fail(self):
        base = self.three(messages=[text()] * 20)
        now = self.three(messages=[text()] * 15 + [text(state="sent")] * 5)
        self.assertTrue(any("texts confirmed" in why
                            for why in gate.regressions(now, base)))

    def test_one_late_text_in_twenty_is_within_slack(self):
        base = self.three(messages=[text()] * 20)
        now = self.three(messages=[text()] * 19 + [text(state="sent")])
        self.assertEqual(gate.regressions(now, base), [])

    def test_a_file_that_never_finished_fails(self):
        base = self.three(messages=[file()])
        now = self.three(messages=[file(available=False)])
        self.assertTrue(any("files complete" in why
                            for why in gate.regressions(now, base)))

    def test_a_step_failing_now_fails(self):
        base = self.three(steps=[{"step": "carrier tor", "ok": False}])
        now = self.three(steps=[{"step": "carrier tor", "ok": False},
                                {"step": "carrier email", "ok": False}])
        why = gate.regressions(now, base)
        self.assertEqual(len(why), 1)
        self.assertIn("carrier email", why[0])
        self.assertNotIn("carrier tor", why[0])

    def test_call_trouble_counts_only_when_much_worse(self):
        base = self.three(trouble={"a: sends backed up": 40})
        self.assertEqual(gate.regressions(
            self.three(trouble={"a: sends backed up": 70}), base), [])
        self.assertTrue(gate.regressions(
            self.three(trouble={"a: sends backed up": 400}), base))

    def test_budgets_judge_the_app_itself(self):
        smooth = self.three(perf=perf())
        self.assertEqual(gate.over_budget(smooth), [])
        janky = self.run_folder(
            android=report(perf=perf(slow_share=0.05, p95=20.0)),
            linux=report(perf=perf(slow_share=0.02)),
            windows=report(perf=perf(handling=80.0)))
        why = gate.over_budget(janky)
        # The phone may drop more frames, and 20 ms is within its 32 ms.
        self.assertFalse(any(w.startswith("android") for w in why))
        self.assertIn("linux: 2.0% of frames slow", why)
        self.assertTrue(any(w.startswith("windows: messages handled") for w in why))
        few = self.three(perf=perf(frames=50, slow_share=0.5, p95=90.0))
        self.assertEqual(gate.over_budget(few), [], "too few frames to judge")

    def test_slower_handling_than_last_time_is_a_regression(self):
        base = self.three(perf=perf(handling=10.0))
        self.assertEqual(gate.regressions(self.three(perf=perf(handling=14.0)), base), [])
        why = gate.regressions(self.three(perf=perf(handling=45.0)), base)
        self.assertTrue(any("messages handled in 45 ms" in w for w in why))

    def test_budgets_apply_only_when_asked(self):
        base = self.three(perf=perf())
        slow = self.three(perf=perf(handling=60.0, p95=8.0))
        self.assertEqual(
            [w for w in gate.regressions(slow, None) if "handled" in w], [])
        self.assertTrue(gate.regressions(slow, None, budgets=True))
        self.assertTrue(gate.regressions(slow, base, budgets=True))

    def test_check_exits_1_on_a_regression(self):
        folder = pathlib.Path(tempfile.mkdtemp())
        for name in gate.DEVICES:
            (folder / f"{name}.json").write_text(
                json.dumps(report(messages=[file()])))
        baseline = folder / "gate-baseline.out"
        self.assertEqual(gate.main(["record", str(baseline), f"lan={folder}"]), 0)
        self.assertEqual(gate.main(["check", str(baseline), f"lan={folder}"]), 0)
        for name in gate.DEVICES:
            (folder / f"{name}.json").write_text(
                json.dumps(report(messages=[file(available=False)])))
        self.assertEqual(gate.main(["check", str(baseline), f"lan={folder}"]), 1)


class ProfileGateTest(unittest.TestCase):
    build = "debug-synthetic@abcd1234"

    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.folder = pathlib.Path(root.name)
        self.reports = {}
        for device in gate.DEVICES:
            data = perf(frames=100)
            data["frames"].update(sampledFrames=100, slow=0,
                                  buildP50Ms=4, rasterP50Ms=2,
                                  buildRunMaxMs=12, rasterRunMaxMs=10)
            data["handling"].update(p50Ms=1, maxMs=30)
            data["frameCapture"] = {
                "mode": "profile", "registered": True, "bindingAvailable": True,
                "dispatcherListenerChanged": False, "timingBatches": 5,
                "current": {"dispatcherListener": True, "hasRenderView": True,
                            "firstFrameRasterized": True},
            }
            self.reports[device] = dict(
                report(perf=data, steps=[dict(step="only TransportKind.lan", ok=True, result="lan")]),
                kind="contacts", onlyTransport="lan",
                name=f"lab-{device}", deviceId=f"peer-{device}", build=self.build)

    def write(self):
        for device, data in self.reports.items():
            (self.folder / f"{device}.json").write_text(json.dumps(data))

    def pilot(self):
        self.write()
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            status = gate.main(["performance", self.build, str(self.folder)])
        return status, output.getvalue()

    def test_profile_budget_pass_leaves_startup_and_idle_separate(self):
        # A long run retains exactly the most recent 4096 samples.
        self.reports["windows"]["performance"]["frames"].update(
            frames=9000, sampledFrames=4096, slow=90, slowShare=.01,
            buildP95Ms=16, buildRunMaxMs=55)
        self.reports["android"]["performance"]["frames"].update(
            slow=10, slowShare=.10, rasterP95Ms=32, rasterRunMaxMs=35)
        status, out = self.pilot()
        self.assertEqual(status, 0)
        self.assertIn("Profile frame and handling budgets met", out)
        self.assertIn("Startup latency: UNVERIFIED", out)
        self.assertIn("Idle CPU: UNVERIFIED", out)
        self.assertEqual(len(list(self.folder.iterdir())), 3)

    def test_measured_budget_failures_and_unverified_coverage_are_distinct(self):
        self.reports["android"]["performance"]["frameCapture"]["mode"] = "debug"
        self.reports["linux"]["performance"]["frames"].update(
            slow=10, slowShare=.1, buildP95Ms=17, buildRunMaxMs=60)
        self.reports["windows"]["performance"]["handling"].update(
            p95Ms=51, maxMs=55)
        status, out = self.pilot()
        self.assertEqual(status, 1)
        self.assertIn("UNVERIFIED: android: profile mode required", out)
        self.assertIn("OVER BUDGET: linux: 10.0% of frames slow", out)
        self.assertIn("OVER BUDGET: linux: p95 frame 17.0 ms", out)
        self.assertIn("OVER BUDGET: windows: messages handled in 51 ms", out)

    def test_idle_only_samples_do_not_imply_a_frame_or_cold_start_pass(self):
        linux = self.reports["linux"]
        linux["idle"] = {"seconds": 10}
        linux["performance"].update(
            dartEntryToFirstRasterNotificationUs=123456,
            idleCpu={"elapsedUs": 10000000, "processUs": 50000})
        linux["performance"]["frames"]["frames"] = 2
        windows = self.reports["windows"]
        windows["idle"] = {"seconds": 10}
        windows["performance"]["idleCpu"] = {"elapsedUs": 10001000, "processUs": 0}
        status, out = self.pilot()
        self.assertEqual(status, 1)
        self.assertIn("linux: fewer than 100", out)
        self.assertIn("123.456 ms (Dart entry to first raster notification)", out)
        self.assertIn("50000 us over 10000000 us (0.500% of one core)", out)
        self.assertIn("windows: Startup latency: UNVERIFIED. Idle CPU: 0 us", out)
        self.assertIn("android: Startup latency: UNVERIFIED. Idle CPU: UNVERIFIED", out)
        for value in (None, -1, True):
            linux["performance"]["idleCpu"]["processUs"] = value
            self.assertIn("Idle CPU: UNVERIFIED", gate._supplementary(linux))

    def test_pilot_rejects_mixed_participants_and_warm_phases(self):
        for change in ({"onlyTransport": "matrix"}, {"kind": "burst"},
                       {"deviceId": "peer-linux"}, {"phase": "warm"},
                       {"deadlineReached": True}, {"name": "lab-android"}):
            with self.subTest(change=change):
                original = self.reports["windows"]
                self.reports["windows"] = {**original, **change}
                status, out = self.pilot()
                self.assertEqual(status, 1)
                self.assertIn("windows: incomplete or mismatched run", out)
                self.reports["windows"] = original

    def test_no_false_success_for_missing_malformed_or_stale_samples(self):
        data = self.reports["linux"]["performance"]
        for group, key, value in [
                ("frameCapture", "registered", False),
                ("frameCapture", "dispatcherListenerChanged", True),
                ("frameCapture", "timingBatches", 0),
                ("frameCapture", "current", {"engineFrameNumber": 100}),
                ("frames", "frames", 0), ("frames", "frames", 99),
                ("frames", "sampledFrames", 99), ("frames", "slowShare", .5),
                ("frames", "slow", False), ("frames", "rasterP95Ms", None),
                ("frames", "buildP95Ms", float("nan")),
                ("frames", "rasterP50Ms", -1), ("frames", "buildRunMaxMs", 1),
                ("handling", "count", 0), ("handling", "count", True),
                ("handling", "p95Ms", float("inf"))]:
            with self.subTest(group=group, key=key, value=value):
                old = data[group][key]
                data[group][key] = value
                self.assertTrue(gate._profile_gaps(self.reports["linux"]))
                data[group][key] = old
        self.reports["linux"].pop("performance")
        self.reports["windows"]["build"] = "older"
        del self.reports["android"]
        status, out = self.pilot()
        self.assertEqual(status, 1)
        self.assertIn("linux: missing performance", out)
        self.assertIn("windows: incomplete or mismatched run", out)
        self.assertIn("android: missing report", out)

    def test_route_requires_one_completed_selector_per_device(self):
        for invalid in ([], [None], [dict(step="only TransportKind.lan", ok=True)],
                        [dict(step="only TransportKind.lan", ok=True, result="iroh")],
                        [dict(step="only TransportKind.lan", ok=1, result="lan")],
                        [dict(step="only TransportKind.lan", ok=False, result="lan")],
                        [dict(step="only TransportKind.lan", ok=True, result="lan")] * 2,
                        [dict(step="only TransportKind.iroh", ok=True, result="lan")]):
            with self.subTest(steps=invalid):
                self.reports["windows"]["steps"] = invalid
                with self.assertRaisesRegex(SystemExit, "route evidence"):
                    gate._validate_reports("lan-normal-contacts", self.reports, self.build)

    def test_combined_run_rejects_an_unreported_route_override(self):
        for report in self.reports.values():
            report.update(onlyTransport=None, steps=[])
        gate._validate_reports("all-normal-contacts", self.reports, self.build)
        self.reports["linux"]["steps"] = [dict(step="only TransportKind.lan", ok=True, result="lan")]
        with self.assertRaisesRegex(SystemExit, "route evidence"):
            gate._validate_reports("all-normal-contacts", self.reports, self.build)

    def test_setup_must_succeed_before_selecting_a_carrier(self):
        for route, setup in (("nostr", "carrier nostr"), ("matrix", "matrix"),
                             ("deltaChat", "carrier email"), ("tor", "carrier tor"),
                             ("bitchat", "carrier bitchat"), ("reticulum", "carrier reticulum")):
            label = f"{route}-normal-contacts"
            selected = dict(step="only TransportKind." + route, ok=True, result=route)
            for device, report in self.reports.items():
                ready = dict(step=setup, ok=True)
                if route == "matrix":
                    ready.update(result=f"lab-{device}")
                report.update(onlyTransport=route, steps=[ready, selected])
            self.assertEqual(gate._validate_reports(label, self.reports, None), self.build)
            ready = self.reports["linux"]["steps"][0]
            failed = [[selected], [selected, ready], [ready, ready, selected],
                      [dict(ready, ok=False), selected]]
            if route == "matrix":
                failed.append([dict(ready, result="lab-windows"), selected])
            for bad in failed:
                with self.subTest(route=route, steps=bad):
                    self.reports["linux"]["steps"] = bad
                    with self.assertRaisesRegex(SystemExit, "route evidence"):
                        gate._validate_reports(label, self.reports, self.build)

    def test_only_full_qualification_requires_profile_evidence_before_promotion(self):
        baseline = self.folder / "baseline.out"
        archive = self.folder / "archive.out"
        label = f"lan-normal-contacts={self.folder}"
        self.write()
        self.assertEqual(gate.main(["record", str(baseline), label]), 0)
        original = baseline.read_bytes()
        self.reports["windows"]["performance"]["frames"]["frames"] = 0
        self.write()
        command = ["qualify", str(baseline), str(archive)]
        with self.assertRaisesRegex(SystemExit, "windows: UNVERIFIED"):
            gate.main(command + ["--budgets", label])
        self.assertFalse(archive.exists())
        self.assertEqual(baseline.read_bytes(), original)
        self.assertEqual(gate.main(command + [label]), 0)
        self.assertTrue(archive.exists())


if __name__ == "__main__":
    unittest.main()

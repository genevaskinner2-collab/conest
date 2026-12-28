"""Three-party media proof, including failures formerly invisible to the gate."""
import json
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import call_evidence  # noqa: E402
import gate  # noqa: E402


def call_reports(order="normal"):
    names = ("android", "linux", "windows")
    owner = "windows" if order == "normal" else "android"
    stats = dict(sent=21, received=18, played_frames=14)
    reports = {}
    for device in names:
        peers = {p: 9 for p in names if p != device}
        group = dict(groupCall="room", group="lab", stats=stats.copy(),
                     frames=dict(scope="audio-payloads-v1", sent=peers.copy(), heard=peers.copy()))
        chats = [dict(deviceId=p, contact="lab-" + p, messages=[]) for p in peers]
        chats.append(dict(group="lab-all", groupId="lab", messages=[]))
        report = reports[device] = dict(deviceId=device, kind="calls", calls=[], timings=[],
                                        chats=chats, name="lab-" + device, build="fixture")
        if device == owner:
            report["steps"] = [dict(step="group", ok=True, result="lab")]
            group.update(task="group-call", mostParticipants=3, groupId="lab", group="lab-all")
            report["timings"] = [group] + [
                dict(task="call", call=p, deviceId=p, ms=12, stats=stats.copy()) for p in peers]
            # The direct-call watcher records outbound calls here as well.
            report["calls"] = [dict(call=p, stats=stats.copy()) for p in peers]
        else:
            report["steps"] = [dict(step="joined lab-all", ok=True, result=20)]
            report["calls"] = [group, dict(call=device, stats=stats.copy())]
    return reports


class CallEvidenceTest(unittest.TestCase):
    def test_group_creator_must_match_the_release_call_order(self):
        for order, opposite in (("normal", "reverse"), ("reverse", "normal")):
            with self.subTest(order=order):
                reports = call_reports(order)
                self.assertEqual(call_evidence.problems(reports), [])
                self.assertEqual(gate._validate_reports(f"all-{order}-calls", reports,
                                                        "fixture"), "fixture")
                with self.assertRaises(SystemExit):
                    gate._validate_reports(f"all-{opposite}-calls", reports, "fixture")

    def test_qualifying_calls_bind_media_to_this_group_and_participants(self):
        def swap_files(r):
            r["android"], r["linux"] = r["linux"], r["android"]

        def different_group(r):
            # Internally consistent audio from a different session.
            r["windows"]["timings"][0]["groupId"] = "previous"
            for peer in ("android", "linux"):
                r[peer]["calls"][0]["group"] = "previous"

        for mutation in (
                swap_files, different_group,
                lambda r: r["windows"]["steps"].clear(),
                lambda r: r["linux"]["chats"].pop(),
                lambda r: r["android"]["chats"][0].update(deviceId="unrelated"),
                lambda r: r["windows"]["calls"].append(r["linux"]["calls"][0]),
                lambda r: r["linux"].update(phase="old")):
            reports = call_reports()
            mutation(reports)
            self.assertEqual(call_evidence.problems(reports), [])
            with self.assertRaises(SystemExit):
                gate._validate_reports("all-normal-calls", reports, "fixture")

    def test_complete_match(self):
        self.assertEqual(call_evidence.problems(call_reports()), [])

    def test_missing_initiator_and_empty_runs(self):
        for reports in ({}, {n: {} for n in gate.DEVICES}, call_reports()):
            with self.subTest(devices=len(reports)):
                if "windows" in reports:
                    reports["windows"]["timings"] = []
                self.assertTrue(call_evidence.problems(reports))

    def test_old_mixed_counters_cannot_prove_audio(self):
        for name in gate.DEVICES:
            reports = call_reports()
            report = reports[name]
            group = (report["timings"] or report["calls"])[0]
            del group["frames"]["scope"]
            self.assertTrue(call_evidence.problems(reports))

    def test_bad_evidence(self):
        for mutation in (
                lambda r: r["windows"]["timings"][0].update(mostParticipants=2),
                lambda r: r["android"]["calls"][0].update(groupCall="prior-room"),
                lambda r: r["android"]["calls"][0]["frames"]["heard"].update(linux=0),
                lambda r: r["android"]["calls"][0]["frames"].update(sent={}),
                lambda r: r["linux"]["calls"][1]["stats"].update(sent=0),
                lambda r: r["linux"]["calls"][1]["stats"].update(played_frames=0),
                lambda r: r["linux"]["calls"][1]["stats"].update(received=0),
                lambda r: r["windows"]["timings"][1].update(ms=None),
                lambda r: r["windows"]["timings"][1]["stats"].update(received=0),
                lambda r: r["windows"]["timings"][1]["stats"].update(played_frames=False),
                lambda r: r["linux"].update(deadlineReached=True),
                lambda r: r["linux"].update(deviceId="android")):
            reports = call_reports()
            mutation(reports)
            self.assertTrue(call_evidence.problems(reports))

    def test_missing_media_cannot_replace_baseline(self):
        with tempfile.TemporaryDirectory() as root:
            base = pathlib.Path(root).parent / (pathlib.Path(root).name + ".baseline")
            self.addCleanup(base.unlink, missing_ok=True)
            args = [str(base), "all-normal-calls=" + root]
            for name, report in call_reports().items():
                (pathlib.Path(root) / (name + ".json")).write_text(json.dumps(report))
            self.assertEqual(gate.main(["record", *args]), 0)
            original = base.read_bytes()
            (pathlib.Path(root) / "android.json").write_text("{}")
            self.assertEqual(gate.main(["check", *args]), 1)
            self.assertEqual(gate.main(["record", *args]), 1)
            self.assertEqual(base.read_bytes(), original)

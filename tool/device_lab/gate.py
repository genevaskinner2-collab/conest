"""The release gate: what each lab run delivered, against the last gate
that passed. A run is named by its label (transport and order, such as
"nostr-normal"), so the same run is compared with itself.

  python3 gate.py preflight <baseline.json> <label> ...
  python3 gate.py qualify <baseline.json> <archive.json> [--budgets] <label>=<run folder> ...
  python3 gate.py record <out.json> <label>=<run folder> ...
  python3 gate.py check <baseline.json> [--budgets] <label>=<run folder> ...

Qualification requires a complete baseline before any lab operations. It
archives and promotes only the exact reports checked, all from one build.

`check` prints each regression and exits 1 when there is one; with no
baseline yet (the file missing) it only checks that every device reported.
With --budgets (the full gate, before a stable) the app's own stutter and
latency must also stay within fixed budgets, whatever the baseline.
"""
import json
import os
import pathlib
import re
import tempfile
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import deadlines  # noqa: E402
import call_evidence  # noqa: E402

DEVICES = ("android", "linux", "windows")
# Confirmed texts may fall this much (as a share) before it is a regression:
# a carrier's timing varies from run to run.
TEXT_SLACK = 0.05
# Frame trouble in calls is noisy: a regression only above twice the
# baseline and this many more.
TROUBLE_FLOOR = 50
# Frames are judged only with enough of them drawn.
MIN_FRAMES = 100
# The full gate's budgets for the app itself (not the network).
DESKTOP_SLOW_SHARE = 0.01
DESKTOP_FRAME_P95_MS = 16.0
PHONE_FRAME_P95_MS = 32.0
HANDLING_P95_MS = 50.0


def _reports(folder):
    reports = {}
    for path in sorted(pathlib.Path(folder).glob("*.json")):
        if "." in path.stem:
            continue
        try:
            reports[path.stem] = json.loads(path.read_text())
        except (ValueError, OSError):
            pass
    return reports


def metrics(folder):
    """The numbers one run is judged by."""
    return _metrics(_reports(folder))


def _metrics(reports):
    out = {
        "devices": sorted(reports),
        "texts_out": 0,
        "texts_confirmed": 0,
        "texts_in": 0,
        "files_in": 0,
        "files_complete": 0,
        "failed_steps": [],
        # Which deadlines were missed (task and group, not the times).
        "missed_deadlines": sorted({
            f"{task} {group}"
            for task, group, _, _, _, _, _, ok in deadlines.evaluate(reports)
            if not ok}),
        # Additive diagnostics only. The legacy deadline and baseline
        # comparison above remain unchanged until schema-1 coverage exists.
        "file_delivery": deadlines.file_delivery_metrics(reports),
        "frame_trouble": 0,
        # Per device: the app's own frames and message handling.
        "performance": {},
    }
    for name, report in reports.items():
        perf = report.get("performance") or {}
        frames = perf.get("frames") or {}
        handling = perf.get("handling") or {}
        out["performance"][name] = {
            "frames": frames.get("frames", 0),
            "slow_share": frames.get("slowShare", 0.0),
            "frame_p95_ms": max(frames.get("buildP95Ms", 0.0),
                                frames.get("rasterP95Ms", 0.0)),
            "handling_p95_ms": handling.get("p95Ms", 0.0),
        }
        for chat in report.get("chats", []):
            for m in chat.get("messages", []):
                if m.get("file"):
                    if not m.get("outbound"):
                        out["files_in"] += 1
                        out["files_complete"] += bool(m.get("available"))
                    continue
                if m.get("outbound"):
                    out["texts_out"] += 1
                    out["texts_confirmed"] += m.get("state") in ("delivered", "read")
                else:
                    out["texts_in"] += 1
        for step in report.get("steps", []):
            if not step.get("ok"):
                out["failed_steps"].append(f"{name}: {step.get('step')}")
        calls = list(report.get("calls", [])) + [
            t for t in report.get("timings", []) if t.get("task") == "group-call"]
        for call in calls:
            out["frame_trouble"] += sum(
                (call.get("frames") or {}).get("trouble", {}).values())
    out["failed_steps"].sort()
    return out


def over_budget(current):
    """Where the app itself stutters or is slow, whatever the baseline."""
    why = []
    for device, perf in sorted(current.get("performance", {}).items()):
        phone = device.startswith("android")
        if perf["frames"] >= MIN_FRAMES:
            if not phone and perf["slow_share"] > DESKTOP_SLOW_SHARE:
                why.append(f"{device}: {perf['slow_share']:.1%} of frames slow")
            limit = PHONE_FRAME_P95_MS if phone else DESKTOP_FRAME_P95_MS
            if perf["frame_p95_ms"] > limit:
                why.append(f"{device}: p95 frame {perf['frame_p95_ms']:.1f} ms")
        if perf["handling_p95_ms"] > HANDLING_P95_MS:
            why.append(f"{device}: messages handled in "
                       f"{perf['handling_p95_ms']:.0f} ms (p95)")
    return why


def _perf_regressions(current, baseline):
    why = []
    before = baseline.get("performance", {})
    for device, perf in sorted(current.get("performance", {}).items()):
        old = before.get(device)
        if not old:
            continue
        if (perf["frames"] >= MIN_FRAMES and old["frames"] >= MIN_FRAMES
                and perf["slow_share"] > 2 * old["slow_share"]
                and perf["slow_share"] > old["slow_share"] + 0.01):
            why.append(f"{device}: slow frames {perf['slow_share']:.1%}"
                       f" (was {old['slow_share']:.1%})")
        if (perf["handling_p95_ms"] > 1.5 * old["handling_p95_ms"]
                and perf["handling_p95_ms"] > old["handling_p95_ms"] + 20):
            why.append(f"{device}: messages handled in "
                       f"{perf['handling_p95_ms']:.0f} ms p95"
                       f" (was {old['handling_p95_ms']:.0f})")
    return why


def regressions(current, baseline, budgets=False):
    """Why [current] is worse than [baseline] (both from [metrics]); with
    [budgets], also where it is over the app's own budgets."""
    why = over_budget(current) if budgets else []
    why.extend(current.get("call_problems", []))
    missing = sorted(set(DEVICES) - set(current["devices"]))
    if missing:
        why.append("no report from " + ", ".join(missing))
    if baseline is None:
        return why

    def share(m):
        return m["texts_confirmed"] / m["texts_out"] if m["texts_out"] else 1.0

    if share(current) < share(baseline) - TEXT_SLACK:
        why.append(
            f"texts confirmed {current['texts_confirmed']}/{current['texts_out']}"
            f" (was {baseline['texts_confirmed']}/{baseline['texts_out']})")
    if current["texts_in"] < baseline["texts_in"] * (1 - TEXT_SLACK):
        why.append(f"texts received {current['texts_in']}"
                   f" (was {baseline['texts_in']})")
    if current["files_complete"] < baseline["files_complete"]:
        why.append(
            f"files complete {current['files_complete']}/{current['files_in']}"
            f" (was {baseline['files_complete']}/{baseline['files_in']})")
    new_steps = sorted(set(current["failed_steps"]) - set(baseline["failed_steps"]))
    if new_steps:
        why.append("steps failing now: " + "; ".join(new_steps))
    new_late = sorted(
        set(current["missed_deadlines"]) - set(baseline["missed_deadlines"]))
    if new_late:
        why.append("deadlines missed now: " + ", ".join(new_late))
    if (current["frame_trouble"] > 2 * baseline["frame_trouble"]
            and current["frame_trouble"] > baseline["frame_trouble"] + TROUBLE_FLOOR):
        why.append(f"call frame trouble {current['frame_trouble']}"
                   f" (was {baseline['frame_trouble']})")
    why.extend(_perf_regressions(current, baseline))
    return why


def _baseline(path, labels):
    try:
        baseline = json.loads(path.read_text())
    except (OSError, ValueError):
        raise SystemExit("Missing or unreadable gate baseline.") from None
    if not labels or len(set(labels)) != len(labels) or not isinstance(baseline, dict):
        raise SystemExit("Invalid gate plan or baseline.")
    for label in labels:
        row = baseline.get(label)
        if (not isinstance(row, dict) or
                not set(DEVICES).issubset(row.get("devices") or []) or
                not {"texts_out", "texts_in", "texts_confirmed", "files_complete",
                     "files_in", "failed_steps", "missed_deadlines", "frame_trouble"} <= row.keys() or
                (label.endswith("-burst") and not row["texts_out"])):
            raise SystemExit(f"{label}: missing or incomplete baseline.")
    return baseline


def _validate_burst(label, order, reports, devices):
    # lab.sh starts the group owner last. Its creation result ties every
    # participant to this run even if a stale folder has the same build.
    owner = "android" if order == "reverse" else "windows"
    created = [(name, step.get("result")) for name, report in reports.items()
               for step in report.get("steps", []) if step.get("step") == "group" and step.get("ok")]
    if len(created) != 1 or created[0][0] != owner or not created[0][1]:
        raise SystemExit(f"{label}: missing or incorrect group owner.")
    for name, report in reports.items():
        others = devices - {report["deviceId"]}
        chats = report.get("chats", [])
        direct = [chat.get("deviceId") for chat in chats if not chat.get("group")]
        groups = [chat.get("groupId") for chat in chats if chat.get("group")]
        if len(direct) != len(others) or set(direct) != others or groups != [created[0][1]]:
            raise SystemExit(f"{label}: missing peers or mismatched group on {name}.")
        for chat in chats:
            numbers = [int(match[1]) for msg in chat.get("messages", [])
                       if msg.get("outbound") and
                       (match := re.match(r"lab burst ([0-9]+) from ", msg.get("body") or ""))]
            if sorted(numbers) != list(range(1, 21)):
                raise SystemExit(f"{label}: incomplete or duplicate burst on {name}.")
        # A route may cap direct files. Preserve its explicit skipped step,
        # distinct from a missing attempt or evidence of received bytes.
        steps = [s.get("step") or "" for s in report.get("steps", [])]
        for mib in (1, 10, 50):
            for prefix, total in (("burst file ", len(others)), ("burst group file ", 1)):
                attempts = [s for s in steps if s.startswith(prefix) and s.endswith(f" {mib << 20}")]
                if len(attempts) != total or len(set(attempts)) != total:
                    raise SystemExit(f"{label}: missing or repeated {mib} MiB file step on {name}.")


def _validate_reports(label, reports, build):
    route, order, kind = label.split("-")
    if route == "all":
        route = ""
    if not set(DEVICES).issubset(reports):
        raise SystemExit(f"{label}: missing device report.")
    devices = set()
    for name, report in reports.items():
        identity = report.get("deviceId")
        if not identity or identity in devices:
            raise SystemExit(f"{label}: missing or repeated device identity.")
        devices.add(identity)
        build = build or report.get("build")
        if not build or report.get("build") != build:
            raise SystemExit(f"{label}: missing or different build on {name}.")
        if (report.get("kind") != kind or report.get("deadlineReached") or
                (report.get("onlyTransport") or "") != route):
            raise SystemExit(f"{label}: incomplete or mismatched run on {name}.")
        if kind == "burst":
            outgoing = [msg for chat in report.get("chats", [])
                        for msg in chat.get("messages", []) if msg.get("outbound")]
            if not any(msg.get("file") for msg in outgoing):
                raise SystemExit(f"{label}: no outgoing file on {name}.")
    if kind == "burst":
        _validate_burst(label, order, reports, devices)
    return build


def _promote(path, archive, runs):
    # The archived report must exist before the last passing baseline changes.
    payload = json.dumps(runs, indent=1, sort_keys=True)
    with archive.open("x") as stream:
        stream.write(payload)
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        pending = pathlib.Path(tmp) / path.name
        with pending.open("w") as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        pending.replace(path)


def _runs(args, *, qualifying=False):
    runs = {}
    build = os.getenv("CONEST_GATE_BUILD") if qualifying else None
    for arg in args:
        label, _, folder = arg.partition("=")
        if not folder:
            raise SystemExit(f"not label=folder: {arg}")
        reports = _reports(folder)
        if qualifying:
            build = _validate_reports(label, reports, build)
        runs[label] = _metrics(reports)
        if qualifying:
            runs[label]["build"] = build
        if label.endswith("-calls"):
            runs[label]["call_problems"] = call_evidence.problems(reports)
    return runs


def main(argv):
    if len(argv) < 3 or argv[0] not in ("record", "check", "preflight", "qualify"):
        raise SystemExit(__doc__)
    path = pathlib.Path(argv[1])
    rest = argv[2:]
    if argv[0] == "preflight":
        _baseline(path, rest)
        return 0
    qualifying = argv[0] == "qualify"
    if qualifying:
        archive = pathlib.Path(rest.pop(0))
    budgets = "--budgets" in rest
    args = [arg for arg in rest if arg != "--budgets"]
    if qualifying:
        baseline = _baseline(path, [arg.partition("=")[0] for arg in args])
    runs = _runs(args, qualifying=qualifying)
    if argv[0] == "record":
        if any(run.get("call_problems") for run in runs.values()):
            print("Incomplete call evidence. Baseline unchanged.")
            return 1
        path.write_text(json.dumps(runs, indent=1, sort_keys=True))
        return 0
    if not qualifying:
        baseline = json.loads(path.read_text()) if path.exists() else {}
    failed = False
    for label, current in runs.items():
        why = regressions(current, baseline.get(label), budgets=budgets)
        status = "REGRESSION" if why else "ok"
        print(f"{label}: {status}" + ("" if not why else ": " + "; ".join(why)))
        failed |= bool(why)
    if not failed and qualifying:
        _promote(path, archive, runs)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

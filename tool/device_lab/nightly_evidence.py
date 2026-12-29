"""Read-only evidence audit of retained Debug reports for a nightly candidate.

  python3 nightly_evidence.py BUILD --statuses STATUS.json [--baseline QUICK.json] \
      all-normal-burst=DIR all-reverse-burst=DIR conestRelay-normal-burst=DIR \
      iroh-normal-burst=DIR nostr-normal-burst=DIR matrix-normal-burst=DIR \
      deltaChat-normal-burst=DIR all-normal-calls=DIR

BUILD is the packaged debug-N-SHA@SHA protocol ID. STATUS maps each label to
its actual lab.sh exit code or {"exitCode": 0, "deadlineSeconds": 2700}.
A missing status is unverified. Optional baseline comparisons use quick gate
rules. No baseline is created or promoted. An audit pass applies only to
the reported observations, never to the full release criteria.
"""
import argparse
import datetime
import json
from pathlib import Path
import re
import sys

if __package__:
    from . import gate
else:
    import gate


LABELS = ("all-normal-burst", "all-reverse-burst",
          "conestRelay-normal-burst", "iroh-normal-burst", "nostr-normal-burst",
          "matrix-normal-burst", "deltaChat-normal-burst", "all-normal-calls")
DEFAULT_DEADLINE = 2700  # lab.sh DEADLINE, excluding the optional idle interval
ROUTES = {"conestRelay": {"conestRelay"}, "iroh": {"irohDirect", "irohRelay"},
          "nostr": {"nostrCarrier"}, "matrix": {"matrixCarrier"},
          "deltaChat": {"emailCarrier"}}
DATA_ERRORS = (ValueError, KeyError, TypeError, AttributeError, IndexError, OSError,
               OverflowError, RecursionError, SystemExit)


class AuditGap(ValueError):
    """Fixed diagnostic only. Never pass a participant or report value here."""


def _require(condition, reason="Invalid trial evidence"):
    if not condition:
        raise AuditGap(reason)


def _unique(items):
    result = dict(items)
    _require(len(result) == len(items))
    return result


def _load(path):
    _require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 32 * 1024**2)
    return json.loads(path.read_bytes(), object_pairs_hook=_unique,
                      parse_constant=lambda _: _require(False))


def _utc(text):
    value = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
    _require(value.utcoffset() == datetime.timedelta())
    return value


def _status(value, default):
    if type(value) is int:
        value = {"exitCode": value}
    _require(type(value) is dict and value.keys() <= {"exitCode", "deadlineSeconds"})
    code = value["exitCode"]
    limit = value.get("deadlineSeconds", default)
    _require(type(code) is int and 0 <= code <= 255 and type(limit) is int and limit > 0)
    return code, limit


def _participant(device, report, position, previous, limit):
    """Check writer evidence beyond the shared route, group and burst checks."""
    identity = report["deviceId"]
    _require(type(identity) is str and identity.strip() and report["name"] == "lab-" + device
             and report.get("phase") is None and report.get("deadlineReached", False) is False,
             "Incorrect participant, partial phase or timeout")
    start, finish = _utc(report["startedAt"]), _utc(report["finishedAt"])
    # Do not order different machines' clocks against one another.
    _require(start < finish and (previous is None or start >= previous), "Stale or overlapping scenario")
    end = finish
    if "idle" in report:
        idle = report["idle"]
        end = _utc(idle["from"])
        _require(type(idle["seconds"]) is int and idle["seconds"] > 0 and end < finish)
    _require(0 < (end - start).total_seconds() <= limit, "Run exceeded its deadline")
    steps = report["steps"]
    _require(all(type(s.get("ok")) is bool for s in steps))
    _require([s.get("result") for s in steps if s["step"] == "identity" and s["ok"]] == [identity])
    _require([s["step"] for s in steps if s["step"].startswith("accept-invite-")] ==
             [f"accept-invite-{i}" for i in range(position)], "Incorrect invitation order")
    _require(sum(s["step"] == "joined lab-all" for s in steps) == int(position < 2))
    paired = report["pairedAfterInviteMs"]
    _require(type(paired) is dict and set(paired) == {f"lab-{i + 1}" for i in range(position)}
             and all(type(ms) is int and ms >= 0 for ms in paired.values()), "Missing contact timings")
    return finish


def _routes(route, reports):
    # The selector validates configuration. Confirmed payload observations
    # must also belong to the requested dedicated route.
    identities = {r["deviceId"] for r in reports.values()}
    for report in reports.values():
        for chat in report["chats"]:
            for message in chat["messages"]:
                if not message.get("outbound") or message.get("file"):
                    continue
                receipts = gate.deadlines._confirmed(message)
                peers = identities - {report["deviceId"]} if chat.get("group") else {chat["deviceId"]}
                _require(set(receipts) == peers, "Missing or unexpected burst receipt")
                if route in ROUTES:
                    _require(all(r in ROUTES[route] for _, r in receipts.values()),
                             "Receipt used a different route")


def _performance(report):
    gaps = gate._profile_gaps(report)
    perf = report.get("performance")

    def count(section, key):
        source = perf.get(section) if isinstance(perf, dict) else None
        value = source.get(key) if isinstance(source, dict) else None
        return value if type(value) is int and value >= 0 else None

    sample = dict(frames=count("frames", "frames"),
                  retained_frames=count("frames", "sampledFrames"),
                  handling_count=count("handling", "count"),
                  timing_batches=count("frameCapture", "timingBatches"),
                  supplementary=gate._supplementary(report))
    if gaps:
        sample["unverified"] = gaps
    else:
        sample.update(gate._performance(report))
    return sample


def _scenario(label, folder, build, limit, previous, used, baseline):
    _require(folder.is_dir() and not folder.is_symlink() and
             {p.name for p in folder.glob("*.json") if "." not in p.stem}
             == {f"{d}.json" for d in gate.DEVICES})
    reports = {d: _load(folder / f"{d}.json") for d in gate.DEVICES}
    try:
        gate._validate_reports(label, reports, build)
    except SystemExit as error:
        # The shared validator names only the fixed label and one of the
        # three known devices. Never pass arbitrary report steps through.
        raise AuditGap(str(error)) from None
    route, order, kind = label.split("-")
    sequence = gate.DEVICES if order == "normal" else gate.DEVICES[::-1]
    ends = {d: _participant(d, reports[d], i, previous.get(d), limit)
            for i, d in enumerate(sequence)}
    # Every scenario uses FRESH=1. A repeated identity signals a reused
    # report or profile, even if its package tag and role happen to match.
    identities = {r["deviceId"] for r in reports.values()}
    _require(used.isdisjoint(identities), "Fresh participant identity reused")
    used.update(identities)
    previous.update(ends)
    if kind == "burst":
        _routes(route, reports)
    metrics = gate._metrics(reports)
    if kind == "calls":
        metrics["call_problems"] = gate.call_evidence.problems(reports)
    devices = {d: _performance(r) for d, r in reports.items()}
    verified = {d: m for d, m in devices.items() if "unverified" not in m}
    missed = gate.over_budget({"performance": verified})
    comparisons = gate.regressions(metrics, baseline) if baseline is not None else None
    # _metrics uses deadlines.evaluate on the original reports. Keep
    # absolute misses distinct from quick's new-misses-only comparison.
    return dict(devices=devices, budgetMisses=missed,
                failedSteps=len(metrics["failed_steps"]), missedDeadlines=len(metrics["missed_deadlines"]),
                callProblems=metrics.get("call_problems", []),
                quickRegressions=None if comparisons is None else len(comparisons))


def audit(build, paths, *, statuses=None, baseline=None, deadline=DEFAULT_DEADLINE):
    _require(re.fullmatch(r"debug-[1-9][0-9]{0,13}-([a-f0-9]{40})@\1", build)
             and type(deadline) is int and deadline > 0)
    pairs = [p.partition("=") for p in paths]
    _require(tuple(label for label, _, _ in pairs) == LABELS and all(path for _, _, path in pairs))
    if statuses is not None:
        _require(type(statuses) is dict and set(statuses) == set(LABELS))
    if baseline is not None:
        baseline = gate._baseline(Path(baseline), LABELS)
    result = dict(scope="offline Debug quick evidence", build=build, releaseQualified=False,
                  quickComparison="checked" if baseline is not None else "UNVERIFIED",
                  unverified=["engine frame timestamps and presentation latency",
                              "app-added latency from user action to visible result",
                              "native cold startup, idle CPU budgets, memory and wakeups"],
                  scenarios={})
    previous, used = {}, set()
    passed = True
    for label, _, path in pairs:
        code, limit = (None, deadline) if statuses is None else _status(statuses[label], deadline)
        try:
            row = _scenario(label, Path(path), build, limit, previous, used,
                            None if baseline is None else baseline[label])
            if (row["failedSteps"] or row["missedDeadlines"] or row["callProblems"] or
                    row["quickRegressions"] or row["budgetMisses"] or
                    any("unverified" in m for m in row["devices"].values())):
                passed = False
        except AuditGap as error:
            row = {"unverified": str(error)}
            passed = False
        except DATA_ERRORS:
            # Never include paths, raw exceptions, step names, or participant IDs.
            row = {"unverified": "invalid or incomplete scenario, roles, route or timestamps"}
            passed = False
        row.update(exitCode=code, deadlineSeconds=limit)
        if code != 0:
            row["runner"] = "UNVERIFIED" if code is None else "failed"
            passed = False
        result["scenarios"][label] = row
    result["observationsPassed"] = passed
    return result


def main(args):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build")
    parser.add_argument("paths", nargs="+")
    parser.add_argument("--statuses", type=Path)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--deadline-seconds", type=int, default=DEFAULT_DEADLINE)
    options = parser.parse_args(args)
    try:
        statuses = None if options.statuses is None else _load(options.statuses)
        report = audit(options.build, options.paths, statuses=statuses, baseline=options.baseline,
                       deadline=options.deadline_seconds)
    except DATA_ERRORS:
        print("Invalid build, ordered quick plan, runner status or baseline.", file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, allow_nan=False))
    return int(not report["observationsPassed"])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

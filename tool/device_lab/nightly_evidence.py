"""Evidence collection and read-only audit for a nightly Debug candidate.

  python3 nightly_evidence.py BUILD --statuses STATUS.json [--baseline QUICK.json] \
      all-normal-burst=DIR all-reverse-burst=DIR conestRelay-normal-burst=DIR \
      iroh-normal-burst=DIR nostr-normal-burst=DIR matrix-normal-burst=DIR \
      deltaChat-normal-burst=DIR all-normal-calls=DIR

BUILD is the packaged debug-N-SHA@SHA protocol ID. STATUS maps each label to
its actual lab.sh exit code or {"exitCode": 0, "deadlineSeconds": 2700}.
A missing status is unverified. Optional baseline comparisons use quick gate
rules. The comparator stays unchanged. An audit pass applies only to
the reported observations, never to the full release criteria.

The runner's begin and record operations pin a private comparator and
checkpoint the exit codes and any stop reason. When using that journal,
the read-only audit always checks its pinned comparator.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile

if __package__:
    from . import gate
else:
    import gate


LABELS = ("all-normal-burst", "all-reverse-burst",
          "conestRelay-normal-burst", "iroh-normal-burst", "nostr-normal-burst",
          "matrix-normal-burst", "deltaChat-normal-burst", "all-normal-calls")
DEFAULT_DEADLINE = 2700  # lab.sh DEADLINE, excluding the optional idle interval
ROUTES = gate.BURST_ROUTES
BUILD = re.compile(r"debug-[1-9][0-9]{0,13}-([a-f0-9]{40})@\1")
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


def _read(path):
    _require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 32 * 1024**2)
    return path.read_bytes()


def _load(path):
    return json.loads(_read(path), object_pairs_hook=_unique,
                      parse_constant=lambda _: _require(False))


def _utc(text):
    value = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
    _require(value.utcoffset() == datetime.timedelta())
    return value


def _status(value, default, *, build, run):
    if type(value) is int:
        value = {"exitCode": value}
    _require(type(value) is dict)
    if "run" in value or "build" in value:
        _require(value.keys() - {"stop"} == {"exitCode", "deadlineSeconds", "build", "run"}
                 and value["build"] == build and value["run"] == run
                 and re.fullmatch(r"[0-9]{8}T[0-9]{6}Z-[1-9][0-9]*-[0-9]+", run)
                 and ("stop" not in value or value["stop"] in ("interrupted", "cleanup unverified")))
    else:
        _require("exitCode" in value and value.keys() <= {"exitCode", "deadlineSeconds"})
    code = value["exitCode"]
    limit = value.get("deadlineSeconds", default)
    _require(type(code) is int and 0 <= code <= 255 and type(limit) is int and limit > 0)
    return code, limit, value.get("stop")


def _validate_sequence(rows, build):
    _require(tuple(rows) == LABELS[:len(rows)])
    owner = None
    for index, row in enumerate(rows.values()):
        _require(type(row) is dict and "run" in row)
        _, _, stop = _status(row, None, build=build, run=row["run"])
        _, pid, position = row["run"].split("-")
        _require(position == str(index) and owner in (None, pid))
        _require(not stop or index == len(rows) - 1)
        owner = pid


def _trial(build, comparator):
    return dict(build=build, baselineSha256=hashlib.sha256(comparator).hexdigest())


def _pinned_baseline(root, build):
    pinned = root / "baseline.json"
    _require(not root.is_symlink() and _load(root / "trial.json") == _trial(build, _read(pinned)))
    return pinned


def _checkpoint(path, content):
    with tempfile.TemporaryDirectory(dir=path.parent) as temp:
        pending = Path(temp) / path.name
        with pending.open("xb") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        pending.replace(path)
    directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def _journal(args):
    command, folder, build, *fields = args
    root = Path(folder)
    statuses = root / "statuses.json"
    _require(root.is_absolute() and BUILD.fullmatch(build))
    if command == "begin":
        source, *labels = fields
        _require(tuple(labels) == LABELS)
        comparator = _read(Path(source))
        root.mkdir(mode=0o700)
        pinned = root / "baseline.json"
        _checkpoint(pinned, comparator)
        _load(pinned)
        gate._baseline(pinned, LABELS)
        _checkpoint(root / "trial.json", json.dumps(_trial(build, comparator)).encode())
        _checkpoint(statuses, b"{}")
        return
    label, run, code, limit, *stop = fields
    _require(len(stop) <= 1 and Path.cwd().samefile(root))
    _pinned_baseline(root, build)
    rows = _load(statuses)
    _require(type(rows) is dict and label not in rows)
    rows[label] = dict(exitCode=int(code), deadlineSeconds=int(limit), build=build, run=run)
    if stop and stop[0]:
        rows[label]["stop"] = stop[0]
    _validate_sequence(rows, build)
    _checkpoint(statuses, json.dumps(rows, indent=2).encode())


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
    _require([s["ok"] for s in steps if s["step"] == "invite"] == [True], "Missing participant invitation")
    _require([s["step"] for s in steps if s["step"].startswith("accept-invite-")] ==
             [f"accept-invite-{i}" for i in range(position)], "Incorrect invitation order")
    _require(sum(s["step"] == "joined lab-all" for s in steps) == int(position < 2))
    paired = report["pairedAfterInviteMs"]
    _require(type(paired) is dict and set(paired) == {f"lab-{i + 1}" for i in range(position)}
             and all(type(ms) is int and ms >= 0 for ms in paired.values()), "Missing contact timings")
    return finish


def _missing_group_routes(reports):
    # A receiver may have the entire file without a provable single data
    # path. A receipt's ingress cannot stand in for the path of its pieces.
    count = 0
    for report in reports.values():
        only = report.get("onlyTransport")
        for chat in report["chats"]:
            if not chat.get("group"):
                continue
            for item in chat["messages"]:
                if not item.get("file") or item.get("outbound") or item.get("available") is not True:
                    continue
                route = item.get("verifiedDataRoute")
                if not gate.deadlines.group_file_route(route, only):
                    count += 1
    return count


def _burst_files(reports):
    """Match successful publications with the copies on the intended peers."""
    devices = {r["deviceId"] for r in reports.values()}
    sizes = (1 << 20, 10 << 20, 50 << 20)
    expected, received = set(), set()
    skipped = 0
    for report in reports.values():
        _require(type(report.get("fileTimingSchema")) is int and report["fileTimingSchema"] == 1,
                 "Missing file timing schema")
        author = report["deviceId"]
        only = report.get("onlyTransport")
        steps = {step["step"]: step for step in report["steps"]}
        for chat in report["chats"]:
            group = bool(chat.get("group"))
            target = chat["group"] if group else chat["contact"]
            peers = devices - {author} if group else {chat["deviceId"]}
            prefix = "burst group file" if group else "burst file"
            sent = {}
            for item in chat["messages"]:
                if not item.get("file"):
                    continue
                size, message = item.get("bytes"), item.get("id")
                _require(type(message) is str and message and type(item.get("outbound")) is bool
                         and type(size) is int and size in sizes and item["file"] == f"lab-{size}.bin",
                         "Invalid burst file identity or size")
                if not item["outbound"]:
                    source = item.get("fileAuthorDeviceId") if group else chat["deviceId"]
                    key = (source, author, group, message, size)
                    ms = item.get("fileCompletionMs")
                    _require(key not in received and item.get("available") is True
                             and type(ms) is int and ms >= 0, "Duplicate or incomplete burst file")
                    received.add(key)
                    continue
                times = item.get("fileConfirmationsMs")
                _require(size not in sent and item.get("fileTimingClockQuality") == "sender-local-wall-clock"
                         and type(item.get("fileConfirmationExpected")) is int
                         and item["fileConfirmationExpected"] == len(peers)
                         and type(times) is list and len(times) == len(peers)
                         and all(type(ms) is int and ms >= 0 for ms in times)
                         and (not group or set(item.get("recipients", {})) == peers),
                         "Duplicate burst file or missing peer confirmation")
                sent[size] = message
                expected.update((author, peer, group, message, size) for peer in peers)
            for size in sizes:
                step = steps.get(f"{prefix} {target} {size}")
                _require(step is not None, "Burst file step did not match a chat")
                result = step.get("result")
                # debugBurstGroupFile checks fixed capabilities. Direct
                # transfers instead use the contact's current size cap.
                if group and (only in ("nostr", "matrix", "deltaChat") or
                              (only == "conestRelay" and size == 50 << 20)):
                    skip = f"skipped: {only} cannot carry group files of this size"
                    _require(size not in sent and result == skip, "Inconsistent group file skip")
                elif not group and result == "skipped: over the size the routes in use carry":
                    _require(size not in sent, "Inconsistent direct file skip")
                else:
                    _require(size in sent and result == (sent[size] if group else None),
                             "Missing or mismatched burst file publication")
                    continue
                skipped += 1
    _require(expected == received, "Missing or unexpected burst file copy")
    return dict(completedCopies=len(received), skippedSteps=skipped)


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
    _, order, kind = label.split("-")
    sequence = gate.DEVICES if order == "normal" else gate.DEVICES[::-1]
    ends = {d: _participant(d, reports[d], i, previous.get(d), limit)
            for i, d in enumerate(sequence)}
    # Every scenario uses FRESH=1. A repeated identity signals a reused
    # report or profile, even if its package tag and role happen to match.
    identities = {r["deviceId"] for r in reports.values()}
    _require(used.isdisjoint(identities), "Fresh participant identity reused")
    used.update(identities)
    previous.update(ends)
    files = _burst_files(reports) if kind == "burst" else None
    timings = gate.deadlines.evaluate(reports)
    metrics = gate._metrics(reports, deadline_rows=timings)
    if kind == "calls":
        metrics["call_problems"] = gate.call_evidence.problems(reports)
    devices = {d: _performance(r) for d, r in reports.items()}
    verified = {d: m for d, m in devices.items() if "unverified" not in m}
    missed = gate.over_budget({"performance": verified})
    comparisons = gate.regressions(metrics, baseline) if baseline is not None else None
    # A missing sample sorts last. Keep incomplete timing groups separate
    # from measured overruns without changing the historical comparator.
    missing = sum(row[5] is None for row in timings)
    return dict(devices=devices, budgetMisses=missed, files=files,
                failedSteps=len(metrics["failed_steps"]), missingTimings=missing,
                unverifiedGroupFileRoutes=_missing_group_routes(reports),
                missedDeadlines=sum(not row[-1] and row[5] is not None for row in timings),
                callProblems=metrics.get("call_problems", []),
                quickRegressions=None if comparisons is None else len(comparisons))


def audit(build, paths, *, statuses=None, baseline=None, deadline=DEFAULT_DEADLINE):
    _require(BUILD.fullmatch(build)
             and type(deadline) is int and deadline > 0)
    pairs = [p.partition("=") for p in paths]
    _require(tuple(label for label, _, _ in pairs) == LABELS and all(path for _, _, path in pairs))
    if statuses is not None:
        _require(type(statuses) is dict and set(statuses) == set(LABELS))
        # A runner journal binds every result to its own reserved folder.
        # Do not silently downgrade an incomplete row to a legacy exit code.
        bound = [type(status) is dict and "run" in status for status in statuses.values()]
        reports = Path(pairs[0][2]).parent
        if any(bound) or (reports.name == "device-lab-reports" and (reports.parent / "trial.json").exists()):
            _require(all(bound))
            _validate_sequence(statuses, build)
            _require(reports.name == "device-lab-reports" and not reports.is_symlink()
                     and all(Path(path).parent == reports for _, _, path in pairs)
                     and statuses == _load(reports.parent / "statuses.json"))
            pinned = _pinned_baseline(reports.parent, build)
            _require(baseline is None or Path(baseline).samefile(pinned))
            baseline = pinned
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
        code, limit, stop = (None, deadline, None) if statuses is None else _status(
            statuses[label], deadline, build=build, run=Path(path).name)
        try:
            row = _scenario(label, Path(path), build, limit, previous, used,
                            None if baseline is None else baseline[label])
            if (row["failedSteps"] or row["missedDeadlines"] or row["missingTimings"] or
                    row["unverifiedGroupFileRoutes"] or row["callProblems"] or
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
        if stop or code != 0:
            row["runner"] = stop or ("UNVERIFIED" if code is None else "failed")
            passed = False
        result["scenarios"][label] = row
    result["observationsPassed"] = passed
    return result


def main(args):
    if args and args[0] in ("begin", "record"):
        try:
            _journal(args)
        except DATA_ERRORS:
            print("Cannot initialize or checkpoint private quick evidence.", file=sys.stderr)
            return 2
        return 0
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

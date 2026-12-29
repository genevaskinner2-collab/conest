"""How long each task took in a device-lab run, against the deadlines.

Deadlines (user, 2026-10-20), at the 95th percentile:

  route group   small message   contact added/removed, member   1 MB file
  fast          2 s             15 s                            15 s
  mid           15 s            15 s                            15 s
  carrier       30 s            30 s                            -
  exempt        measured only

fast: LAN, Iroh, Conest relays; mid: Tor, Nostr; carrier: email, Matrix;
exempt: Reticulum, the Bluetooth mesh, radios, forwarding through a
contact. Larger files are measured as throughput, without a deadline.

Times come from the reports (debug_auto_run.dart): a sent message's
sender-local receipt observations (legacy remote-clock marks are omitted); contacts
and members coming and going from each device's events, against the
other device's clock (the lab devices are NTP-synced).
"""
import datetime

ROUTE_GROUPS = {
    "lanDirect": "fast", "lanRelay": "fast", "lanLobby": "fast",
    "internetDirect": "fast", "irohDirect": "fast", "irohRelay": "fast",
    "conestRelay": "fast",
    "torOnion": "mid", "nostrCarrier": "mid",
    "emailCarrier": "carrier", "matrixCarrier": "carrier",
    "plainMatrix": "carrier",
}

TRANSPORT_GROUPS = {
    "lan": "fast", "iroh": "fast", "conestRelay": "fast",
    "tor": "mid", "nostr": "mid",
    "deltaChat": "carrier", "matrix": "carrier",
}

DEADLINES_MS = {
    "message": {"fast": 2_000, "mid": 15_000, "carrier": 30_000},
    "contact": {"fast": 15_000, "mid": 15_000, "carrier": 30_000},
    "file 1 MB": {"fast": 15_000, "mid": 15_000},
}

ONE_MB = 1024 * 1024


def route_group(route):
    return ROUTE_GROUPS.get(route, "exempt")


def run_group(report):
    """The deadline group of a whole run: its one transport, or fast."""
    only = report.get("onlyTransport")
    return TRANSPORT_GROUPS.get(only, "exempt") if only else "fast"


def _at(text):
    return datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))


def _confirmed(message):
    """{device or None: (ms, route)}: when each recipient confirmed it."""
    best = {}
    for trace in message.get("traces") or []:
        if trace.get("mark") not in ("confirmed", "reachedDevice"):
            continue
        key = trace.get("device")
        ms = (trace.get("senderReceiptMs") if trace.get("mark") == "confirmed"
              else trace.get("ms"))
        if type(ms) is not int or ms < 0:
            continue
        if key not in best or ms < best[key][0]:
            best[key] = (ms, trace.get("route"))
    return best


def _group_file_copies(reports):
    """Index the receiver's verified bytes. Duplicate copies are ambiguous."""
    copies = {}
    for r in reports.values():
        for chat in r.get("chats", []):
            if chat.get("group") is None or not chat.get("groupId"):
                continue
            for m in chat.get("messages", []):
                if m.get("outbound") is not False or not m.get("file"):
                    continue
                key = (chat["groupId"], m.get("id"), r.get("deviceId"))
                if not all(isinstance(part, str) and part for part in key):
                    continue
                copies[key] = None if key in copies else (r, m)
    return copies


_GROUP_DATA_TRANSPORT = {
    "lanDirect": "lan", "irohDirect": "iroh", "irohRelay": "iroh",
    "conestRelay": "conestRelay", "torOnion": "tor",
}


def group_file_route(route, only):
    """Match the verified data path independently of the receipt path."""
    return (isinstance(route, str) and route in _GROUP_DATA_TRANSPORT
            and only in (None, _GROUP_DATA_TRANSPORT[route]))


def _group_file_confirmed(copies, report, chat, message, recipients):
    """Join one authenticated completion per original recipient to its data path.

    An ACK can take another route. Neither its ingress nor the untagged
    fileConfirmationsMs list identifies how the member received the bytes.
    """
    sender = report.get("deviceId")
    receipts = message.get("groupFileReceipts")
    if (not all(isinstance(part, str) and part for part in
                (sender, chat.get("groupId"), message.get("id"), message.get("file")))
            or sender != message.get("fileAuthorDeviceId")
            or type(message.get("bytes")) is not int or message["bytes"] <= 0
            or message.get("fileTimingClockQuality") != "sender-local-wall-clock"
            or not isinstance(receipts, dict) or not receipts.keys() <= recipients.keys()
            or type(message.get("fileConfirmationExpected")) is not int
            or message["fileConfirmationExpected"] != len(recipients)
            or type(report.get("fileTimingSchema")) is not int or report["fileTimingSchema"] != 1
            or not report.get("build") or not report.get("kind")
            or report.get("deadlineReached")):
        return {}
    confirmed = {}
    for peer, receipt in receipts.items():
        copy = copies.get((chat["groupId"], message["id"], peer))
        if not copy or not isinstance(receipt, dict) or not peer or peer == sender:
            continue
        receiver, item = copy
        ms = receipt.get("senderReceiptMs")
        route = item.get("verifiedDataRoute")
        if (type(ms) is int and ms >= 0
                and group_file_route(route, report.get("onlyTransport"))
                and item.get("fileAuthorDeviceId") == sender
                and item.get("file") == message["file"]
                and type(item.get("bytes")) is int and item["bytes"] == message["bytes"]
                and item.get("available") is True
                and type(item.get("fileCompletionMs")) is int and item["fileCompletionMs"] >= 0
                and not receiver.get("deadlineReached")
                and type(receiver.get("fileTimingSchema")) is int
                and all(receiver.get(k) == report.get(k)
                        for k in ("kind", "phase", "build", "onlyTransport", "fileTimingSchema"))):
            confirmed[peer] = (ms, route)
    return confirmed


def samples(reports):
    """{(task, group): [ms or None (never)]} over every report."""
    out = {}

    def add(task, group, ms):
        out.setdefault((task, group), []).append(ms)

    by_device = {r.get("deviceId"): r for r in reports.values()}
    copies = _group_file_copies(reports)
    for report in reports.values():
        group_of_run = run_group(report)
        for chat in report.get("chats", []):
            in_group = chat.get("group") is not None
            for m in chat.get("messages", []):
                if not m.get("outbound"):
                    # A received offer is neither a complete file nor a
                    # sender-local elapsed time; it supplies no deadline sample.
                    continue
                if m.get("body", "") == "lab-done":
                    continue
                size = m.get("bytes")
                if m.get("file"):
                    task = "file 1 MB" if (size or 0) <= ONE_MB else \
                        f"file {(size or 0) // ONE_MB} MB"
                else:
                    task = "message"
                recipients = m.get("recipients") if in_group else None
                if in_group and (not isinstance(recipients, dict) or not recipients):
                    add(task, group_of_run, None)
                    continue
                confirmed = (_group_file_confirmed(copies, report, chat, m, recipients)
                             if in_group and m.get("file") else _confirmed(m))
                if not in_group and m.get("state") not in ("delivered", "read"):
                    add(task, group_of_run, None)
                    continue
                if isinstance(recipients, dict) and recipients:
                    for peer, state in recipients.items():
                        timing = confirmed.get(peer)
                        if state not in ("delivered", "read") or timing is None:
                            add(task, group_of_run, None)
                        else:
                            ms, route = timing
                            add(task, route_group(route), ms)
                    continue
                if not confirmed:
                    add(task, group_of_run, None)
                    continue
                for ms, route in confirmed.values():
                    add(task, route_group(route), ms)
        for alias, ms in (report.get("pairedAfterInviteMs") or {}).items():
            add("contact", group_of_run, ms)
        # Removals and additions, against the other side's events.
        for timing in report.get("timings") or []:
            task = timing.get("task")
            other = by_device.get(timing.get("deviceId"))
            if task == "add-back":
                add("contact", group_of_run, timing.get("ms"))
                continue
            if task == "message-after-add-back":
                add("message", group_of_run, timing.get("ms"))
                continue
            wanted = {
                "remove": ("contact-gone", "deviceId", report.get("deviceId")),
                "remove-member": ("member-gone", "group", timing.get("group")),
                "add-member": ("member", "group", timing.get("group")),
            }.get(task)
            if wanted is None or other is None or not timing.get("at"):
                if wanted is not None:
                    add("contact", group_of_run, None)
                continue
            event, field, value = wanted
            since = _at(timing["at"])
            seen = [
                (_at(e["at"]) - since) / datetime.timedelta(milliseconds=1)
                for e in other.get("events") or []
                if e.get("event") == event and e.get(field) == value
                and _at(e["at"]) >= since
            ]
            add("contact", group_of_run, int(min(seen)) if seen else None)
    return out


def percentile(values, fraction):
    """Of [ms or None]: None (never happened) counts as longest."""
    ordered = sorted(values, key=lambda v: float("inf") if v is None else v)
    if not ordered:
        return None
    return ordered[min(len(ordered) - 1, int(fraction * len(ordered)))]


def evaluate(reports):
    """Rows: (task, group, n, p50, p95, max, deadline or None, ok)."""
    rows = []
    for (task, group), values in sorted(samples(reports).items()):
        deadline = DEADLINES_MS.get(task, {}).get(group)
        p95 = percentile(values, 0.95)
        ok = all(value is not None for value in values) and (
            deadline is None or (p95 is not None and p95 <= deadline))
        rows.append((task, group, len(values), percentile(values, 0.5), p95,
                     percentile(values, 1.0), deadline, ok))
    return rows


def _fmt(ms):
    return "never" if ms is None else f"{ms / 1000:.1f}s"


def lines(reports):
    out = []
    for task, group, n, p50, p95, top, deadline, ok in evaluate(reports):
        limit = f" (deadline {_fmt(deadline)})" if deadline else ""
        mark = "" if deadline is None else (" ok" if ok else " MISSED")
        out.append(f"  {task:<10} {group:<8} n={n:<3} p50 {_fmt(p50)}"
                   f"  p95 {_fmt(p95)}  max {_fmt(top)}{limit}{mark}")
    return out


def missed(reports):
    return [f"{task} {group} missing timing evidence" if p95 is None or deadline is None
            else f"{task} {group} incomplete or p95 {_fmt(p95)} > {_fmt(deadline)}"
            for task, group, _, _, p95, _, deadline, ok in evaluate(reports)
            if not ok]


def file_delivery_metrics(reports):
    """Receiver full-file completion and sender confirmation, without
    changing the legacy route-mark deadline or baseline comparison.

    New debug reports provide fileCompletionMs on incoming file records and
    fileConfirmationsMs plus fileConfirmationExpected on outgoing records.
    Missing timestamps count as missing samples. Reports without schema 1 are
    reported as legacy coverage and never silently treated as a pass.
    """
    buckets = {}
    run_starts = []
    for report in reports.values():
        value = report.get("startedAt")
        if isinstance(value, str):
            try:
                run_starts.append(_at(value))
            except ValueError:
                continue
    earliest_run_start = min(run_starts) if run_starts else None

    def bucket(group, size, side):
        key = (group, size, side)
        return buckets.setdefault(key, {
            "samples": [], "observed": 0, "missing": 0,
            "legacy": 0, "skewed": 0, "preRun": 0,
        })

    for report in reports.values():
        group = run_group(report)
        current_schema = report.get("fileTimingSchema") == 1
        for chat in report.get("chats", []):
            for message in chat.get("messages", []):
                if not message.get("file"):
                    continue
                size = message.get("bytes") or 0
                size = "1 MB" if size <= ONE_MB else f"{size // ONE_MB} MB"
                # Match _chatReport's own phase filter: sender-local creation
                # for outgoing messages, receiver-local arrival for incoming.
                # Using the remote createdAt on a receiver would hide skewed
                # samples from the explicit clock-quality accounting below.
                message_at = message.get(
                    "at" if message.get("outbound") else "arrivedAt"
                )
                if earliest_run_start is not None and isinstance(message_at, str):
                    try:
                        if _at(message_at) < earliest_run_start:
                            side = ("receiverCompletion" if not message.get("outbound")
                                    else "senderConfirmation")
                            bucket(group, size, side)["preRun"] += 1
                            continue
                    except (TypeError, ValueError):
                        pass
                if not message.get("outbound"):
                    out = bucket(group, size, "receiverCompletion")
                    if not current_schema or "fileCompletionMs" not in message:
                        out["legacy"] += 1
                        continue
                    out["samples"].append(message.get("fileCompletionMs"))
                    value = message.get("fileCompletionMs")
                    if isinstance(value, int) and not isinstance(value, bool):
                        if value < 0:
                            out["skewed"] += 1
                            out["missing"] += 1
                        else:
                            out["observed"] += 1
                    else:
                        out["missing"] += 1
                    continue

                out = bucket(group, size, "senderConfirmation")
                expected = message.get("fileConfirmationExpected")
                confirmations = message.get("fileConfirmationsMs")
                if (not current_schema or not isinstance(expected, int) or
                        isinstance(expected, bool) or expected < 0 or
                        not isinstance(confirmations, list)):
                    out["legacy"] += 1
                    continue
                values = confirmations
                out["samples"].extend(values)
                missing = max(0, expected - len(values))
                out["samples"].extend([None] * missing)
                out["missing"] += missing
                for value in values:
                    if not isinstance(value, int) or isinstance(value, bool):
                        out["missing"] += 1
                    elif value < 0:
                        out["skewed"] += 1
                        out["missing"] += 1
                    else:
                        out["observed"] += 1

    result = {}
    for (group, size, side), data in sorted(buckets.items()):
        values = data["samples"]
        p95 = percentile(values, .95)
        deadline = 15_000 if size == "1 MB" and group == "fast" else None
        result.setdefault(group, {}).setdefault(side, {})[size] = {
            "n": len(values) + data["legacy"],
            "observed": data["observed"],
            "missing": data["missing"],
            "legacy": data["legacy"],
            "skewed": data["skewed"],
            "preRunExcluded": data["preRun"],
            "p95Ms": p95,
            "deadlineMs": deadline,
            "clockQuality": (
                "receiver-local; sender clock correction provenance unavailable"
                if side == "receiverCompletion" else "sender-local wall clock"
            ),
            "elapsedWithinDeadline": (
                p95 is not None and p95 <= deadline and
                data["missing"] == 0 and data["legacy"] == 0
                if deadline is not None else None
            ),
            "deadlineMet": (
                p95 is not None and p95 <= deadline and
                data["missing"] == 0 and data["legacy"] == 0
                if deadline is not None and side == "senderConfirmation" else None
            ),
        }
    return {"schema": 1, "byRunGroup": result}

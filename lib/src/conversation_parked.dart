part of 'messenger_controller.dart';

// These records are immutable. Repeated admissions must not encode every
// other sender's stored ciphertext again just to find its length.
final _parkedSizes = Expando<int>();

int _parkedEnvelopeBytes(HeldEnvelope row) =>
    _parkedSizes[row] ??= utf8.encode(row.envelopeJson).length;

// UTF-8 cannot be shorter than the number of UTF-16 code units. Reject a
// corrupt oversized row without allocating a second copy.
int _parkedAdmissionBytes(HeldEnvelope row) => row.envelopeJson.length > 65536
    ? row.envelopeJson.length
    : _parkedEnvelopeBytes(row);

ParkedAction _parkedAction(HeldEnvelope row, DateTime now, {int? replays}) =>
    parkedAction(
      _parkedAdmissionBytes(row),
      now.difference(row.receivedAt),
      replays ?? row.replays,
    );

List<HeldEnvelope>? _retainedParked(
  List<HeldEnvelope> rows,
  DateTime now, {
  HeldEnvelope? incoming,
}) => retainParked(
  rows,
  incoming: incoming,
  facts: (row) => (
    sender: row.senderDeviceId,
    bytes: _parkedAdmissionBytes(row),
    age: now.difference(row.receivedAt),
    replays: row.replays,
    // A repeat keeps the exact ingress, replay allowance and original
    // lifetime. Matching the sender alone cannot renew another key's lease.
    duplicate:
        incoming != null &&
        row.senderDeviceId == incoming.senderDeviceId &&
        row.peerKey == incoming.peerKey &&
        row.envelopeJson == incoming.envelopeJson,
  ),
);

class _ParkedFlight {
  _ParkedFlight(this.owner, this.peer);
  final Object owner;
  final ContactRecord peer;
  bool again = false;
}

// Nested dispatches in the same zone have their own envelopes. Only this
// exact object may consume a retry, even if the vault changes mid-decrypt.
class _ParkedAttempt {
  _ParkedAttempt(this.envelope);
  static final key = Object();
  final RelayEnvelope envelope;
  bool unreadable = false;
}

extension _ConversationParked on MessengerController {
  bool _expireParked() {
    final rows = _snapshot.parkedUnreadable;
    if (rows.isEmpty) return false;
    final owner = appModeOwner;
    final now = _now().toUtc();
    if (!identical(owner, appModeOwner) ||
        !identical(rows, _snapshot.parkedUnreadable)) {
      return false;
    }
    final kept = _retainedParked(rows, now)!;
    if (identical(rows, kept)) return false;
    _snapshot = _snapshot.copyWith(parkedUnreadable: kept);
    return true;
  }

  bool _parkUnreadable(RelayEnvelope envelope, {bool lanIngress = false}) {
    final attempt = Zone.current[_ParkedAttempt.key];
    if (attempt is _ParkedAttempt && identical(attempt.envelope, envelope)) {
      // The durable original still exists. Settle this batch in one save.
      attempt.unreadable = true;
      return false;
    }
    final owner = appModeOwner;
    if (owner == null ||
        _historyInactive ||
        identity?.deviceId != envelope.recipientDeviceId) {
      return false;
    }
    // A group member need not be a contact. Use the same live peer and
    // revocation rules as bundle delivery and never promote an invitation.
    final contact = _ratchetPeer(envelope.senderDeviceId);
    if (contact == null ||
        contact.accountId != envelope.senderAccountId ||
        contact.publicKeyBase64.isEmpty) {
      return false;
    }
    final now = _now().toUtc();
    if (!identical(owner, appModeOwner) || _historyInactive) return false;
    final live = _ratchetPeer(envelope.senderDeviceId);
    if (live == null || !contact.sameRecipientAs(live)) return false;
    final encoded = jsonEncode(envelope.toJson());
    final incoming = HeldEnvelope(
      senderDeviceId: contact.deviceId,
      conversationId: envelope.conversationId,
      envelopeJson: encoded,
      receivedAt: now,
      peerKey: contact.publicKeyBase64,
      lanIngress: lanIngress,
    );
    final rows = _snapshot.parkedUnreadable;
    final kept = _retainedParked(rows, now, incoming: incoming);
    if (kept == null) return false;
    if (!identical(rows, kept)) {
      _snapshot = _snapshot.copyWith(parkedUnreadable: kept);
    }
    return true;
  }

  void _replayParked(ContactRecord peer) {
    final owner = appModeOwner;
    if (owner == null ||
        _historyInactive ||
        _snapshot.parkedUnreadable.isEmpty) {
      return;
    }
    final id = peer.deviceId;
    final live = _ratchetPeer(id);
    if (live == null || !peer.sameRecipientAs(live)) return;
    final active = _replayingParked[id];
    if (active != null &&
        identical(owner, active.owner) &&
        active.peer.sameRecipientAs(live)) {
      active.again = true;
      return;
    }
    final flight = _ParkedFlight(owner, peer);
    _replayingParked[id] = flight;
    unawaited(_drainParked(flight));
  }

  Future<void> _drainParked(_ParkedFlight flight) async {
    final peer = flight.peer;
    final id = peer.deviceId;
    bool current() {
      if (_historyInactive ||
          !identical(flight.owner, appModeOwner) ||
          !identical(_replayingParked[id], flight)) {
        return false;
      }
      final live = _ratchetPeer(id);
      return live != null && peer.sameRecipientAs(live);
    }

    try {
      do {
        flight.again = false;
        final initial = _snapshot.parkedUnreadable;
        var source = initial;
        Set<HeldEnvelope>? live;
        final completed = Set<HeldEnvelope>.identity();
        final retries = Map<HeldEnvelope, HeldEnvelope>.identity();
        for (final row in initial) {
          if (row.senderDeviceId != id) continue;
          if (!current()) return;
          // Admission, expiry or removal may have retired this exact row
          // while another was being processed. Never reinsert it.
          if (!identical(source, _snapshot.parkedUnreadable)) {
            source = _snapshot.parkedUnreadable;
            live = Set<HeldEnvelope>.identity()..addAll(source);
          }
          if (live != null && !live.contains(row)) continue;
          if (row.peerKey != peer.publicKeyBase64 ||
              row.peerKey.isEmpty ||
              _parkedAction(row, _now().toUtc()) != ParkedAction.retain) {
            completed.add(row);
            continue;
          }
          final RelayEnvelope envelope;
          try {
            envelope = RelayEnvelope.fromJson(
              jsonDecode(row.envelopeJson) as Map<String, dynamic>,
            );
          } catch (_) {
            completed.add(row);
            continue;
          }
          if (envelope.senderDeviceId != id ||
              envelope.senderAccountId != peer.accountId ||
              envelope.recipientDeviceId != identity?.deviceId ||
              envelope.conversationId != row.conversationId) {
            completed.add(row);
            continue;
          }
          if (!current()) return;
          final attempt = _ParkedAttempt(envelope);
          try {
            final result = await runZoned(
              () => _processEnvelopeBatch(
                [envelope],
                ingressKind: row.lanIngress
                    ? PeerRouteKind.lan
                    : PeerRouteKind.relay,
                route: row.lanIngress ? MessageRoute.lanDirect : null,
                failOnProcessingError: true,
              ),
              zoneValues: {_ParkedAttempt.key: attempt},
            );
            if (!current()) return;
            if (result.contended) continue;
          } catch (_) {
            // Keep the durable row for a later bundle. Independent rows
            // still get their turn when processing or a nested save fails.
            continue;
          }
          if (attempt.unreadable &&
              _parkedAction(row, _now().toUtc(), replays: row.replays + 1) ==
                  ParkedAction.retain) {
            retries[row] = HeldEnvelope(
              senderDeviceId: id,
              conversationId: row.conversationId,
              envelopeJson: row.envelopeJson,
              receivedAt: row.receivedAt,
              peerKey: row.peerKey,
              replays: row.replays + 1,
              lanIngress: row.lanIngress,
            );
          } else {
            completed.add(row);
          }
        }
        if (!current()) return;
        if (completed.isNotEmpty || retries.isNotEmpty) {
          final remaining = [
            for (final row in _snapshot.parkedUnreadable)
              if (!completed.contains(row)) retries[row] ?? row,
          ];
          _snapshot = _snapshot.copyWith(parkedUnreadable: remaining);
          await _saveSnapshotSilently(notify: false);
        }
      } while (flight.again && current());
    } catch (_) {
      if (current()) {
        recordError('vault', 'Could not finish parked inbox recovery.');
      }
    } finally {
      if (identical(_replayingParked[id], flight)) _replayingParked.remove(id);
    }
  }
}

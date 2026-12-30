part of 'messenger_controller.dart';

typedef _OverlapCopy = ({RelayEnvelope envelope, MessageRoute route});

final class _EnvelopeFlights {
  final entries = ConversationFlights<_OverlapCopy>();

  bool contains(String id) => entries.contains(id);
  void retire() => entries.retire();

  EnvelopeScope _scope(RelayEnvelope row) => (
    sender: row.senderDeviceId,
    account: row.senderAccountId,
    recipient: row.recipientDeviceId,
    conversation: row.conversationId,
    kind: row.kind,
  );

  bool begin(RelayEnvelope row) => entries.begin(
    row.messageId,
    row.kind == 'direct_message' || row.kind == 'group_message'
        ? _scope(row)
        : null,
  );

  void overlap(RelayEnvelope row, MessageRoute route) {
    // Received wire envelopes do not retain deferred encryption callbacks.
    if (row.lazy != null) return;
    final units =
        row.messageId.length +
        row.senderDeviceId.length +
        row.senderAccountId.length +
        row.recipientDeviceId.length +
        row.kind.length +
        row.conversationId.length +
        (row.ciphertextBase64?.length ?? 0) +
        (row.payloadBase64?.length ?? 0) +
        (row.macBase64?.length ?? 0) +
        (row.nonceBase64?.length ?? 0) +
        (row.acknowledgedMessageId?.length ?? 0);
    entries.overlap(row.messageId, _scope(row), units, (
      envelope: row,
      route: route,
    ));
  }
}

extension _ConversationFlightDispatch on MessengerController {
  Future<void> _replayOverlap(_OverlapCopy copy) => runZoned(
    () => _replayAckForSeenEnvelope(copy.envelope),
    zoneValues: {MessengerController._ingressRouteKey: copy.route},
  );

  void _finishEnvelopeFlight(
    _EnvelopeFlights flights,
    RelayEnvelope envelope,
    bool refused,
  ) {
    if (!identical(flights, _inFlightEnvelopeIds)) return;
    final id = envelope.messageId;
    unawaited(flights.entries.finish(id, refused ? null : _replayOverlap));
    _resumeSiblingAfterFlight(id);
    if (_waitingContactInbox.isNotEmpty && _waitingContactInbox.remove(id)) {
      _resumeContactInbox();
    }
  }
}

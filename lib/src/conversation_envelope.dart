part of 'messenger_controller.dart';

final _inboundControls = RegExp(r'[\x00-\x1f\x7f]');

bool _inboundField(String value, int max) =>
    value.isNotEmpty &&
    value.length <= max &&
    !_inboundControls.hasMatch(value);

extension _ConversationEnvelope on MessengerController {
  bool _isValidInboundEnvelope(RelayEnvelope envelope) {
    final me = _snapshot.identity;
    if (me == null ||
        !_inboundField(envelope.kind, 64) ||
        !_inboundField(envelope.messageId, 160) ||
        !_inboundField(envelope.conversationId, 256) ||
        !_inboundField(envelope.senderAccountId, 160) ||
        !_inboundField(envelope.senderDeviceId, 160) ||
        !_inboundField(envelope.recipientDeviceId, 160)) {
      return false;
    }
    final version = envelope.protocolVersion;
    final plan = inboundPlan(
      protocol: version,
      ageMicros:
          _now().microsecondsSinceEpoch -
          envelope.createdAt.microsecondsSinceEpoch,
      kind: envelope.kind,
      addressed:
          envelope.recipientDeviceId == me.deviceId &&
          envelope.senderDeviceId != me.deviceId,
      linkOpen: _linkAsNew != null || _linkAsExisting != null,
      pairKind: version == 2 && _v2PairwiseKinds.contains(envelope.kind),
      sessionKind:
          version == 3 && ratchetedEnvelopeKinds.contains(envelope.kind),
      sessionReady: _ratchet != null,
      sessionType: envelope.ratchetType,
      payload: envelope.payloadBase64 != null,
      nonce: envelope.nonceBase64 != null,
      encrypted: envelope.ciphertextBase64 != null,
      mac: envelope.macBase64 != null,
    );
    switch (plan) {
      case EnvelopePlan.drop:
        return false;
      case EnvelopePlan.lobby:
        return _validLobbyEnvelope(envelope, me);
      case EnvelopePlan.link:
        // The link handler checks the sealed payload only while linking.
        return envelope.payloadBase64!.length <= maxLinkMessageBytes * 2;
      case EnvelopePlan.exchange:
        // Repeated requests still go through the handler's pinned key checks.
        return inboundBase64Bytes(
              envelope.payloadBase64!,
              _maxBootstrapPayloadBytes,
            ) >=
            0;
      case EnvelopePlan.pair:
        if (inboundBase64Bytes(envelope.nonceBase64!, 12) != 12 ||
            inboundBase64Bytes(envelope.macBase64!, 16) != 16) {
          return false;
        }
        continue encrypted;
      encrypted:
      case EnvelopePlan.session:
        return inboundBase64Bytes(
              envelope.ciphertextBase64!,
              _maxEncryptedEnvelopeCiphertextBytes,
            ) >=
            0;
    }
  }
}

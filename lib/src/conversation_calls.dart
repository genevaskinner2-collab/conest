part of 'messenger_controller.dart';

extension _ConversationCalls on MessengerController {
  void _retireVoiceSignaling() {
    final service = _voiceCallService;
    _voiceCallService = null;
    unawaited(_voiceCallChanges?.cancel());
    _voiceCallChanges = null;
    if (service != null) {
      _voiceCallSoundCues.reset();
      if (service.mediaBusy) _retiredVoiceMedia = service;
      unawaited(service.dispose());
    }
    _voiceCallMediaSecrets.clear();
    _voiceCallPeerKeys.clear();
    _voiceCallReplayWindows.clear();
    _voiceCallFrameCallId = null;
    _voiceCallFrameSequence = 0;
    _voiceCallNoncePrefix = null;
    _setVoiceCallNetworkCongested(false);
  }

  /// Replies leave the receive turn immediately. A peer can retry a dropped
  /// membership, exchange, call or session request when capacity returns.
  void _afterProcessing(String what, Future<void> Function() send) {
    if (_disposed) return;
    if (!_replyWindow.start(send, (error) {
      if (!_disposed) appendDebugLog('$what not sent: $error');
    })) {
      appendDebugLog('$what not sent: too many replies waiting.');
    }
  }

  CallPlan _signalPlan(
    VoiceCallSignal signal,
    ContactRecord contact, {
    required bool outbound,
  }) {
    final session = _voiceCallService?.active;
    final me = identity;
    final local = outbound ? signal.senderDeviceId : signal.recipientDeviceId;
    final remote = outbound ? signal.recipientDeviceId : signal.senderDeviceId;
    final invite = signal.action == 'invite';
    return planCall(
      signal.action,
      outbound: outbound,
      authorized:
          !_historyInactive &&
          local == me?.deviceId &&
          remote != local &&
          contact.deviceId == remote &&
          contact.canSendOutbound &&
          !contact.ownDevice,
      active:
          session != null &&
          session.state != VoiceCallState.ended &&
          session.callId == signal.callId &&
          session.peerDeviceId == remote,
      originator: session?.outgoing == true,
      ringing: session?.state == VoiceCallState.ringing,
      enabled: me?.experimentalVoiceCallsEnabled == true,
      media: invite && _canUseIrohForContact(contact, asleepOk: true),
      capable:
          contact.featureCapabilityVersion >= 1 &&
          contact.featureCapabilities.contains(
            ApplicationCapability.voiceCallsV1,
          ),
      foregroundAllowed:
          kIsWeb ||
          !Platform.isAndroid ||
          _appInForeground ||
          me?.androidBackgroundCallsEnabled == true,
      ageMicros: invite
          ? _now().microsecondsSinceEpoch -
                signal.issuedAt.microsecondsSinceEpoch
          : 0,
    );
  }

  void _refreshCallCapabilities(ContactRecord contact) {
    unawaited(
      _sendReciprocalContactExchange(
        contact,
        recipientKnowsIdentity: true,
        requestPeerCapabilities: true,
      ),
    );
  }

  bool Function() _callSendGuard(ContactRecord target, VoiceCallSignal signal) {
    final service = _voiceCallService;
    final owner = _directInboxOwner;
    return () {
      if (!identical(owner, _directInboxOwner) ||
          !identical(service, _voiceCallService)) {
        return false;
      }
      final live = _composePeer(target);
      return live != null &&
          _signalPlan(signal, live, outbound: true) == CallPlan.send;
    };
  }

  bool Function() _queuedCallCurrent(
    ContactRecord contact,
    QueuedEnvelopePayload payload,
  ) {
    if (payload.kind == 'voice_call_signal' &&
        payload.conversationId == _crypto.conversationIdFor(contact.deviceId)) {
      try {
        final map = jsonDecode(payload.plaintext);
        if (map is Map<String, dynamic>) {
          return _callSendGuard(contact, VoiceCallSignal.fromJson(map));
        }
      } on Object {
        // A damaged queue entry cannot authorize a call.
      }
    }
    return () => false;
  }

  Future<void> _sendVoiceCallSignal(VoiceCallSignal signal) async {
    final me = _requireIdentity();
    if (signal.senderDeviceId != me.deviceId ||
        signal.recipientDeviceId == me.deviceId) {
      throw StateError('Invalid local voice-call signal identity.');
    }
    final contact = _contactByDeviceId(signal.recipientDeviceId);
    if (contact == null || !contact.canSendOutbound || contact.ownDevice) {
      throw StateError('Voice calls require an approved contact.');
    }
    switch (_signalPlan(signal, contact, outbound: true)) {
      case CallPlan.send:
        break;
      case CallPlan.disabled:
        throw StateError(
          'Experimental voice calls are off. Enable them in Settings to call.',
        );
      case CallPlan.noMedia:
        throw StateError(
          'Voice calls require Iroh to be enabled for this contact.',
        );
      case CallPlan.refresh:
        _refreshCallCapabilities(contact);
        throw StateError(
          'This contact has not confirmed voice-call support. Both devices need a compatible Conest build; retry after their profile updates.',
        );
      default:
        throw StateError('The call is no longer active.');
    }
    final current = _callSendGuard(contact, signal);
    await _cold.wakeFor([
      TransportKind.iroh.name,
    ], linger: const Duration(minutes: 2));
    if (!current()) {
      throw StateError('The call changed while waking the network.');
    }
    final plaintext = await _voiceCallSignalPlaintext(
      signal,
      contact,
      stillCurrent: current,
    );
    if (!current()) throw StateError('The call changed before dispatch.');
    await _enqueueAndDeliverEnvelope(
      contact: _composePeer(contact)!,
      payload: QueuedEnvelopePayload(
        kind: 'voice_call_signal',
        messageId: _randomId('call'),
        conversationId: _crypto.conversationIdFor(contact.deviceId),
        plaintext: plaintext,
        createdAt: _now().toUtc(),
      ),
      kind: PendingAckKind.voiceCallSignal,
      editCurrent: current,
    );
  }

  Future<void> _handleVoiceCallSignal(
    RelayEnvelope envelope,
    PeerRouteKind ingress,
  ) async {
    final service = _voiceCallService;
    final contact = _contactByDeviceId(envelope.senderDeviceId);
    final owner = _directInboxOwner;
    if (service == null ||
        contact == null ||
        contact.ownDevice ||
        !contact.canSendOutbound ||
        envelope.conversationId !=
            _crypto.conversationIdFor(contact.deviceId)) {
      return;
    }
    ContactRecord? livePeer() {
      if (!identical(service, _voiceCallService) ||
          !_directInboxCurrent(owner, envelope) ||
          !_directSenderCurrent(contact, ingress)) {
        return null;
      }
      final peer = _composePeer(contact);
      return peer?.canSendOutbound == true ? peer : null;
    }

    final decoded = await _crypto.decryptMessage(
      contact: contact,
      envelope: envelope,
    );
    final live = livePeer();
    if (live == null) return;
    final value = jsonDecode(decoded);
    if (value is! Map<String, dynamic>) return;
    final signal = VoiceCallSignal.fromJson(value);
    final plan = _signalPlan(signal, live, outbound: false);
    if (plan == CallPlan.ignore) return;
    final mediaSecret = value['mediaSecret'];
    List<int>? secret;
    if (signal.action == 'invite' && mediaSecret is String) {
      if (inboundBase64Bytes(mediaSecret, 32) != 32) return;
      secret = base64Decode(mediaSecret);
    }

    switch (plan) {
      case CallPlan.disabled:
      case CallPlan.noMedia:
      case CallPlan.refresh:
      case CallPlan.busy:
        if (plan == CallPlan.refresh) _refreshCallCapabilities(live);
        _afterProcessing(
          'Call busy reply',
          () => _sendVoiceCallSignal(
            VoiceCallSignal(
              callId: signal.callId,
              action: 'busy',
              senderDeviceId: signal.recipientDeviceId,
              recipientDeviceId: live.deviceId,
              issuedAt: _now().toUtc(),
            ),
          ),
        );
      case CallPlan.receive:
        await service.receiveInvite(
          signal,
          stillCurrent: () {
            final current = livePeer();
            return current != null &&
                _signalPlan(signal, current, outbound: false) ==
                    CallPlan.receive;
          },
          onAdmitted: () {
            // A refused or delayed invitation must never replace active state.
            _voiceCallMediaSecrets.remove(signal.callId);
            _voiceCallPeerKeys.remove('call|${signal.callId}');
            if (secret != null) {
              _rememberVoiceCallMediaSecret(signal.callId, secret);
            }
            unawaited(
              _cold
                  .wakeFor([
                    TransportKind.iroh.name,
                  ], linger: const Duration(minutes: 2))
                  .catchError((Object _) {}),
            );
          },
        );
      case CallPlan.answer:
        await service.onAccepted(callId: signal.callId);
      case CallPlan.finish:
        await service.endRemote(
          reason: switch (signal.action) {
            'busy' => 'Busy',
            'cancel' => 'Remote canceled the call.',
            'reject' => 'Call rejected.',
            _ => 'Remote hang-up',
          },
        );
      case CallPlan.acknowledge:
        // Remote mute updates are informational only.
        break;
      case CallPlan.ignore:
      case CallPlan.send:
        return;
    }
    final ackPeer = livePeer();
    if (ackPeer != null) await _sendAck(contact: ackPeer, envelope: envelope);
  }
}

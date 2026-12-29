part of 'messenger_controller.dart';

extension _ConversationIncoming on MessengerController {
  Future<void> _handleAck(RelayEnvelope envelope) async {
    final owner = _contactApprovalGeneration;
    var group = _groupById(envelope.conversationId);
    final contact = group == null
        ? _contactByDeviceId(envelope.senderDeviceId)
        : _groupMemberContact(group, envelope.senderDeviceId);
    if (contact == null || contact.accountId != envelope.senderAccountId) {
      return;
    }
    final decoded = jsonDecode(
      await _measureEnvelopeStage(
        EnvelopeStage.ackDecrypt,
        () => _crypto.decryptMessage(contact: contact, envelope: envelope),
      ),
    );
    if (decoded is! Map<String, dynamic>) return;
    if (group != null) {
      final hook = afterGroupReceiptDecryptionForTesting;
      if (hook != null) await hook(envelope);
    }
    if (_disposed || !identical(owner, _contactApprovalGeneration)) return;
    if (group != null) {
      group = _groupById(envelope.conversationId);
      if (group == null || !_groupReceiptCurrent(group, contact)) return;
    } else {
      final live = _contactByDeviceId(contact.deviceId);
      if (live == null ||
          live.accountId != contact.accountId ||
          !MessengerController._sameKeys(live, contact) ||
          _chatIdFor(live) != _chatIdFor(contact) ||
          envelope.conversationId.startsWith('grp-')) {
        return;
      }
    }
    final receipt = decoded['receipt'];
    final target = decoded['acknowledgedMessageId'];
    final targets = receiptTargets(
      header: envelope.acknowledgedMessageId,
      receipt: receipt,
      primary: target,
      named: decoded['acknowledgedMessageIds'],
    );
    if (targets.isEmpty) return;
    final sameChat =
        group == null &&
        envelope.conversationId == _crypto.conversationIdFor(contact.deviceId);
    if (group == null && !sameChat) return;
    _fileReturns?.opened(envelope.messageId);
    if (sameChat) {
      _acceptedByTraffic(contact, sentAt: envelope.createdAt);
    }
    final routesById = decoded['routesById'];
    final arrivedAtById = decoded['arrivedAtById'];
    var applied = false;
    for (final id in targets) {
      // The routes copies of it arrived by (newer apps name them).
      final Object? namedRoutes = id == target && decoded['routes'] is List
          ? decoded['routes']
          : routesById is Map
          ? routesById[id]
          : null;
      if (_applyReceipt(
        group: group,
        contact: contact,
        envelope: envelope,
        read: receipt == 'read',
        primary: id == target,
        sameChat: sameChat,
        target: id,
        arrivedBy: MessageRoute.namedInReceipt(namedRoutes),
        arrivedAt: _receiptArrivedAt(
          id == target ? decoded['arrivedAt'] : null,
          arrivedAtById is Map ? arrivedAtById[id] : null,
        ),
      )) {
        applied = true;
        if (group != null &&
            receipt == 'delivered' &&
            _debugFileTimings.capturing) {
          final message = _groupMessageById(group.groupId, id);
          if (message != null &&
              message.outbound &&
              message.groupFile != null &&
              message.recipientStates.containsKey(contact.deviceId)) {
            _debugFileTimings.groupAcknowledged(
              id,
              contact.deviceId,
              _now().toUtc().difference(message.createdAt).inMilliseconds,
              _ingressRoute?.name,
            );
          }
        }
      }
    }
    if (!applied) return;
    // When the ack was sent, not when it was fetched: one waiting on a relay
    // for hours does not make the contact look online now.
    final now = _now().toUtc();
    final sentAt = envelope.createdAt.toUtc();
    _reachability.noteTwoWaySuccess(
      contact.deviceId,
      at: sentAt.isAfter(now) ? now : sentAt,
    );
  }

  /// The arrival time a delivery receipt names (their clock), if sane.
  DateTime? _receiptArrivedAt(Object? single, Object? byId) {
    final value = single ?? byId;
    if (value is! String || value.length > 40) return null;
    final at = DateTime.tryParse(value)?.toUtc();
    if (at == null) return null;
    final now = _now().toUtc();
    return at.isAfter(now) ? now : at;
  }

  /// When [id] reached this device (what a delivery receipt names).
  String? _arrivedAtOf(
    ContactRecord contact,
    String conversationId,
    String id,
  ) {
    final group = _groupById(conversationId);
    final message = group == null
        ? _messageById(_chatIdFor(contact), id)
        : _groupMessageById(group.groupId, id);
    return message?.receivedAt?.toUtc().toIso8601String();
  }

  bool _applyReceipt({
    required GroupRecord? group,
    required ContactRecord contact,
    required RelayEnvelope envelope,
    required bool read,
    required bool primary,
    required bool sameChat,
    required String target,
    required Set<MessageRoute>? arrivedBy,
    DateTime? arrivedAt,
  }) {
    final deviceId = contact.deviceId;
    final chatId = _chatIdFor(contact);
    final message = group == null
        ? _messageById(chatId, target)
        : _groupMessageById(group.groupId, target);
    final current = group == null
        ? message?.state
        : message?.recipientStates[deviceId];
    final action = admitReceipt(
      group: group != null,
      primary: primary,
      read: read,
      bound: group?.hasActiveMember(deviceId) ?? sameChat,
      known: message != null,
      outbound: message?.outbound ?? false,
      file: group == null
          ? message?.attachment != null
          : message?.groupFile != null,
      state: current == null ? null : _receiptState(current),
    );
    if (action == ReceiptAction.reject) return false;
    if (action == ReceiptAction.priorOnly) {
      // A caption read can advance earlier confirmed rows. The file
      // itself still needs its own download confirmation.
      if (group == null) {
        _markMessagesReadThroughMessage(
          chatId,
          target,
          reader: deviceId,
          signed: envelope.createdAt,
        );
      } else {
        _updateGroupRecipientState(
          group.groupId,
          target,
          deviceId,
          DeliveryState.read,
          receiptAt: envelope.createdAt,
        );
      }
      return true;
    }
    _noteConfirmed(contact.deviceId, target, arrivedBy: arrivedBy);
    // Came by Nostr: the relays it went through earn their rank.
    if (arrivedBy != null && arrivedBy.contains(MessageRoute.nostrCarrier)) {
      final address = contact.carrierAddress(TransportKind.nostr);
      if (address != null) {
        _nostrChannel?.noteDelivered(
          address,
          sendId: carrierSendId(contact.deviceId, target),
        );
      }
    }
    // A call signal confirms its routes without writing a message trace.
    if (action == ReceiptAction.control) return false;
    final signed = envelope.createdAt.toUtc();
    final now = _now().toUtc();
    _recordReceipt(
      deviceId,
      chatId,
      target,
      read: read,
      at: signed.isAfter(now) ? now : signed,
      signedAt: signed,
      observedAt: now,
      arrivedBy: arrivedBy,
      group: group,
    );
    final receiptAt = read ? signed : arrivedAt ?? signed;
    if (group != null) {
      if (!group.hasActiveMember(deviceId)) return false;
      _updateGroupRecipientState(
        group.groupId,
        target,
        deviceId,
        read ? DeliveryState.read : DeliveryState.delivered,
        receiptAt: receiptAt,
      );
    } else {
      final before = message!.state;
      if (read) {
        _markMessagesReadThroughMessage(
          chatId,
          target,
          reader: deviceId,
          signed: signed,
        );
      } else if (_readThrough.covers(
        chatId,
        deviceId,
        message.createdAt,
        receiptAt,
      )) {
        // Their read receipt for a later message overtook this delivery
        // receipt. This inference applies to this delivery alone.
        _markMessagesReadThroughMessage(chatId, target, targetOnly: true);
      } else {
        _updateMessageState(chatId, target, DeliveryState.delivered);
        _clearOutboundAttempt(chatId, target);
      }
      final after = _messageById(chatId, target)?.state;
      if (after != null && after != before) {
        if (message.attachment case final attachment?) {
          // The guard above requires prior file completion for a read.
          _syncConfirmedFile(chatId, target, attachment);
        } else {
          _syncToOwnDevices({
            'type': 'state',
            'chat': chatId,
            'id': target,
            'state': after == DeliveryState.read ? 'read' : 'delivered',
          });
        }
      }
    }
    return true;
  }

  /// Records on an outgoing message what a receipt from [deviceId] says:
  /// the routes that reached them, and when they read it.
  void _recordReceipt(
    String deviceId,
    String chatId,
    String messageId, {
    required bool read,
    required DateTime at,
    required DateTime signedAt,
    required DateTime observedAt,
    Set<MessageRoute>? arrivedBy,
    GroupRecord? group,
  }) {
    final message = group == null
        ? _messageById(chatId, messageId)
        : _groupMessageById(group.groupId, messageId);
    if (message == null || !message.outbound) return;
    var traced = message.routeTrace;
    for (final route in arrivedBy ?? const <MessageRoute>{}) {
      traced = message
          .copyWith(routeTrace: traced)
          .tracedWith(
            RouteTrace(
              route: route,
              mark: MessageRouteMark.confirmed,
              at: at,
              signedAt: signedAt,
              observedAt: observedAt,
              receiptDeviceId: deviceId,
              deviceId: group == null ? null : deviceId,
            ),
          );
    }
    final readAt = read && !message.recipientReadAt.containsKey(deviceId)
        ? {...message.recipientReadAt, deviceId: at}
        : null;
    if (MessengerController._sameTrace(traced, message.routeTrace) &&
        readAt == null) {
      return;
    }
    final updated = message.copyWith(
      routeTrace: traced,
      recipientReadAt: readAt,
    );
    _carrySendingTextRow(message, updated);
    if (group == null) {
      _upsertMessage(chatId, updated);
    } else {
      _upsertGroupMessage(group.groupId, updated);
    }
  }
}

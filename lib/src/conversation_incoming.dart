part of 'messenger_controller.dart';

typedef _ReceiptObservation = ({
  Set<MessageRoute>? routes,
  DateTime? arrivedAt,
});

extension _ConversationIncoming on MessengerController {
  Future<void> _handleAck(RelayEnvelope envelope) async {
    final owner = _contactApprovalGeneration;
    final inbox = _directInboxOwner;
    bool current() =>
        !_historyInactive &&
        identical(inbox, _directInboxOwner) &&
        identical(owner, _contactApprovalGeneration);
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
    if (!current()) return;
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
    _ReceiptObservation observe(String id) {
      // The routes copies of it arrived by (newer apps name them).
      final Object? namedRoutes = id == target && decoded['routes'] is List
          ? decoded['routes']
          : routesById is Map
          ? routesById[id]
          : null;
      return (
        routes: MessageRoute.namedInReceipt(namedRoutes),
        arrivedAt: _receiptArrivedAt(
          id == target ? decoded['arrivedAt'] : null,
          arrivedAtById is Map ? arrivedAtById[id] : null,
        ),
      );
    }

    final room = group;
    void noteTiming(String id) {
      if (room == null ||
          receipt != 'delivered' ||
          !_debugFileTimings.capturing) {
        return;
      }
      final message = _groupMessageById(room.groupId, id);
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

    if (!current()) return;
    final batch = receipt == 'delivered' && targets.length > 1
        ? _applyDeliveredBatch(
            group: room,
            contact: contact,
            envelope: envelope,
            targets: targets,
            sameChat: sameChat,
            current: current,
            observe: observe,
            noteTiming: noteTiming,
          )
        : null;
    var applied = batch ?? false;
    if (batch == null) {
      for (final id in targets) {
        final evidence = observe(id);
        if (!current()) return;
        if (_applyReceipt(
          current: current,
          group: room,
          contact: contact,
          envelope: envelope,
          read: receipt == 'read',
          primary: id == target,
          sameChat: sameChat,
          target: id,
          arrivedBy: evidence.routes,
          arrivedAt: evidence.arrivedAt,
        )) {
          applied = true;
          noteTiming(id);
        }
      }
    }
    if (!applied || !current()) return;
    // When the ack was sent, not when it was fetched: one waiting on a relay
    // for hours does not make the contact look online now.
    final now = _now().toUtc();
    if (!current()) return;
    final sentAt = envelope.createdAt.toUtc();
    _reachability.noteTwoWaySuccess(
      contact.deviceId,
      at: sentAt.isAfter(now) ? now : sentAt,
    );
  }

  // Resolve every ID before publishing. Mutable or ambiguous histories need
  // the existing per-ID path, which also handles legacy duplicate rows.
  bool? _applyDeliveredBatch({
    required GroupRecord? group,
    required ContactRecord contact,
    required RelayEnvelope envelope,
    required Iterable<String> targets,
    required bool sameChat,
    required bool Function() current,
    required _ReceiptObservation Function(String) observe,
    required void Function(String) noteTiming,
  }) {
    final source = _snapshot;
    bool authorized() =>
        current() &&
        identical(source.contacts, _snapshot.contacts) &&
        identical(source.groups, _snapshot.groups);
    bool live() =>
        authorized() &&
        identical(source.conversations, _snapshot.conversations);
    final device = contact.deviceId;
    final chatId = group?.groupId ?? _chatIdFor(contact);
    final index = source.conversations.indexWhere(
      (row) => group == null
          ? row.kind == ConversationKind.direct && row.peerDeviceId == chatId
          : row.kind == ConversationKind.group && row.id == chatId,
    );
    if (index < 0) return null;
    final chat = source.conversations[index];
    final rows = chat.messages;
    final ordinals = _historyIds.uniqueOrdinals(
      rows,
      targets,
      immutable: _hasImmutableHistory(chat),
    );
    if (ordinals == null) return null;
    final signed = envelope.createdAt.toUtc();
    final entries = <({String id, int slot, Set<MessageRoute>? routes})>[];
    final facts = <DeliveredFact>[];
    for (final entry in ordinals.entries) {
      final row = entry.value < 0 ? null : rows[entry.value];
      final state = group == null ? row?.state : row?.recipientStates[device];
      final evidence = observe(entry.key);
      if (!live()) return false;
      entries.add((id: entry.key, slot: entry.value, routes: evidence.routes));
      facts.add((
        known: row != null,
        outbound: row?.outbound ?? false,
        file: group == null ? row?.attachment != null : row?.groupFile != null,
        state: state == null ? null : _receiptState(state),
        covered:
            row != null &&
            row.outbound &&
            _readThrough.covers(
              chatId,
              device,
              row.createdAt,
              evidence.arrivedAt ?? signed,
              group: group != null,
            ),
      ));
    }
    final decisions = deliveredBatch(
      facts,
      group: group != null,
      bound: group?.hasActiveMember(device) ?? sameChat,
    );
    final patches = <int, ChatMessage>{};
    var applied = false;
    for (final (i, decision) in decisions.indexed) {
      if (!decision.records) continue;
      final entry = entries[i];
      final original = rows[entry.slot];
      final now = _now().toUtc();
      if (!live()) return false;
      var next = group != null && _groupChatHidden(chatId)
          ? original
          : _withReceiptTrace(
              original,
              device,
              read: false,
              at: signed.isAfter(now) ? now : signed,
              signedAt: signed,
              observedAt: now,
              arrivedBy: entry.routes,
              group: group,
            );
      if (decision.state case final state?) {
        final value = _deliveryState(state);
        if (group == null) {
          if (next.state != value) next = next.copyWith(state: value);
        } else {
          final states = {...next.recipientStates, device: value};
          final aggregate = _aggregateGroupDeliveryState(states, group: group);
          if (next.recipientStates[device] != value ||
              next.state != aggregate) {
            next = next.copyWith(state: aggregate, recipientStates: states);
          }
        }
      }
      if (!identical(next, original)) patches[entry.slot] = next;
      applied = true;
    }
    if (!live()) return false;
    if (patches.isNotEmpty) {
      final base = rows is _OwnedChatHistory ? rows._rows : rows;
      final changed = HistoryChange.replaceOrdinals(base, patches);
      if (!live()) return false;
      for (final entry in patches.entries) {
        _carrySendingTextRow(rows[entry.key], entry.value);
      }
      _publishReceiptRows(
        index,
        chat,
        changed,
        immutable: true,
        batch: patches,
      );
      ActivityCounters.instance.noteRebuild('receiptBatch');
    }
    final published = _snapshot.conversations[index];
    bool stillPublished() =>
        authorized() &&
        index < _snapshot.conversations.length &&
        identical(published, _snapshot.conversations[index]);
    if (applied) _markConversationMutationForBatch();
    for (final (i, decision) in decisions.indexed) {
      if (!stillPublished()) return false;
      if (decision == ReceiptDelivery.reject) continue;
      final entry = entries[i];
      _confirmReceiptRoutes(contact, entry.id, entry.routes);
      if (!stillPublished()) return false;
      if (!decision.records) continue;
      if (decision.clearsAttempt) {
        _clearOutboundAttempt(group == null ? chatId : device, entry.id);
      }
      final next = patches[entry.slot];
      if (next != null && next.state != rows[entry.slot].state) {
        if (group == null) {
          _syncToOwnDevices({
            'type': 'state',
            'chat': chatId,
            'id': entry.id,
            'state': next.state == DeliveryState.read ? 'read' : 'delivered',
          });
        } else {
          _syncGroupMessageToMirrors(chatId, entry.id);
        }
        if (!stillPublished()) return false;
      }
      noteTiming(entry.id);
    }
    return applied;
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
    required bool Function() current,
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
    final previous = group == null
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
      state: previous == null ? null : _receiptState(previous),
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
    _confirmReceiptRoutes(contact, target, arrivedBy);
    // A call signal confirms its routes without writing a message trace.
    if (action == ReceiptAction.control || !current()) return false;
    final signed = envelope.createdAt.toUtc();
    final now = _now().toUtc();
    if (!current()) return false;
    final trace = _receiptTrace(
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
    if (!read && trace != null) {
      _writeTrace(chatId, group, trace.original, trace.updated);
      if (!current()) return false;
    }
    final receiptAt = read ? signed : arrivedAt ?? signed;
    if (group != null) {
      if (!group.hasActiveMember(deviceId)) return false;
      _updateGroupRecipientState(
        group.groupId,
        target,
        deviceId,
        read ? DeliveryState.read : DeliveryState.delivered,
        receiptAt: receiptAt,
        readTrace: read ? trace : null,
      );
    } else {
      final before = message!.state;
      if (read) {
        _markMessagesReadThroughMessage(
          chatId,
          target,
          reader: deviceId,
          signed: signed,
          readTrace: trace,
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
      if (!current()) return false;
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

  void _confirmReceiptRoutes(
    ContactRecord contact,
    String target,
    Set<MessageRoute>? arrivedBy,
  ) {
    _noteConfirmed(contact.deviceId, target, arrivedBy: arrivedBy);
    if (arrivedBy != null && arrivedBy.contains(MessageRoute.nostrCarrier)) {
      final address = contact.carrierAddress(TransportKind.nostr);
      if (address != null) {
        _nostrChannel?.noteDelivered(
          address,
          sendId: carrierSendId(contact.deviceId, target),
        );
      }
    }
  }

  /// Prepare the observation without publishing it separately from a
  /// read boundary. Both changes must refer to the same outgoing row.
  _ReceiptTrace? _receiptTrace(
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
    if (message == null ||
        !message.outbound ||
        (group != null && _groupChatHidden(group.groupId))) {
      return null;
    }
    final updated = _withReceiptTrace(
      message,
      deviceId,
      read: read,
      at: at,
      signedAt: signedAt,
      observedAt: observedAt,
      arrivedBy: arrivedBy,
      group: group,
    );
    return identical(message, updated)
        ? null
        : (original: message, updated: updated);
  }

  ChatMessage _withReceiptTrace(
    ChatMessage message,
    String deviceId, {
    required bool read,
    required DateTime at,
    required DateTime signedAt,
    required DateTime observedAt,
    Set<MessageRoute>? arrivedBy,
    GroupRecord? group,
  }) {
    var traced = message.routeTrace;
    for (final route in arrivedBy ?? const <MessageRoute>{}) {
      traced = message.tracedWith(
        RouteTrace(
          route: route,
          mark: MessageRouteMark.confirmed,
          at: at,
          signedAt: signedAt,
          observedAt: observedAt,
          receiptDeviceId: deviceId,
          deviceId: group == null ? null : deviceId,
        ),
        prior: traced,
      );
    }
    final readAt = read && !message.recipientReadAt.containsKey(deviceId)
        ? {...message.recipientReadAt, deviceId: at}
        : null;
    if (_ConversationTrace._sameTrace(traced, message.routeTrace) &&
        readAt == null) {
      return message;
    }
    return message.copyWith(routeTrace: traced, recipientReadAt: readAt);
  }
}

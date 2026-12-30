part of 'messenger_controller.dart';

typedef _DuplicateKey = (String, String, String);
typedef _RetryTarget = (String, String?, ChatMessage);

extension _ConversationTextRetry on MessengerController {
  // Only immutable histories can keep an index between polls. The rows
  // are candidates, never permission to send: due dates, membership and
  // message state are checked at dispatch.
  TextRetryIndex<ChatMessage>? _waitingTextRows(ConversationRecord? chat) {
    if (chat == null || chat.messages.isEmpty) return null;
    final cacheable = _hasImmutableHistory(chat);
    if (cacheable) {
      final known = _textRetryRows[chat];
      if (known is TextRetryIndex<ChatMessage>) return known;
    }
    ActivityCounters.instance.noteRebuild('textRetryHistory');
    final group = chat.kind == ConversationKind.group;
    if (!group && cacheable && _deliveryCounts.knownSettled(chat.messages)) {
      final empty = TextRetryIndex<ChatMessage>.empty();
      _textRetryRows[chat] = empty;
      return empty;
    }
    final rows = indexTextRetries<ChatMessage, DeliveryState>(
      chat.messages,
      group: group,
      facts: (row) =>
          _chatDeliveryFacts(row) |
          ((group ? row.groupFile != null : row.attachment != null) ? 32 : 0),
      recipients: (row) => row.recipientStates,
      receipt: _receiptState,
      visible: MessengerController._isRenderableMessage,
      stamp: (row) => row.createdAt.microsecondsSinceEpoch,
      timeline: () => _chatPreviews.ordered(chat),
    );
    if (cacheable) _textRetryRows[chat] = rows;
    return rows;
  }

  // The full conversation index is scoped to this synchronous scan.
  // Transport waits retain only the due messages, never their histories.
  void _collectDueTextRows(
    IdentityRecord me,
    bool force,
    Map<String, List<ChatMessage>> direct,
    Map<String, List<(String, ChatMessage)>> grouped,
  ) {
    TextRetryPass.collect<_RetryTarget>(
      force: force,
      handedOff: (target) => _routeEvidence.handedOff(
        _outboundAttemptKey(target.$1, target.$3.id),
      ),
      selected: (target) {
        final (device, group, message) = target;
        if (group == null) {
          (direct[device] ??= []).add(message);
        } else {
          (grouped[device] ??= []).add((group, message));
        }
      },
      visit: (pass) {
        final chats = ChatListIndex(this);
        void consider(
          String device,
          String? group,
          ChatMessage row,
          DeliveryState state,
        ) {
          final key = _outboundAttemptKey(device, row.id);
          final since = _outboundAttemptedAt[key] ?? row.createdAt;
          pass.add(
            (device, group, row),
            _receiptState(state),
            attempts: _outboundAttemptCount[key] ?? 0,
            elapsedUs:
                DateTime.now().microsecondsSinceEpoch -
                since.microsecondsSinceEpoch,
          );
        }

        for (final contact in _snapshot.contacts) {
          if (contact.isHiddenDevice || !contact.canSendOutbound) continue;
          final device = contact.deviceId;
          final waiting = _waitingTextRows(chats._direct[device]);
          if (waiting == null) continue;
          for (final row in waiting) {
            consider(device, null, row, row.state);
          }
        }
        for (final group in _snapshot.groups) {
          final waiting = _waitingTextRows(chats._groups[group.groupId]);
          if (waiting == null || waiting.isEmpty) continue;
          final members = group.activeMemberDeviceIds.toSet();
          if (!members.contains(me.deviceId)) continue;
          for (final row in waiting) {
            for (final device in waiting.targets(row)) {
              if (!members.contains(device)) continue;
              final state = row.recipientStates[device];
              if (state != null) consider(device, group.groupId, row, state);
            }
          }
        }
      },
    );
  }

  Future<void> _retryUnacknowledgedMessages({bool force = false}) async {
    final owner = _contactApprovalGeneration;
    final inbox = _directInboxOwner;
    bool current() =>
        !_historyInactive &&
        identical(inbox, _directInboxOwner) &&
        conestActive &&
        identical(owner, _contactApprovalGeneration);
    if (!current()) return;
    _offerRatchetBundles();
    // Membership envelopes have their own queue (persisted in the vault)
    // — drain it before regular messages so a freshly-arriving peer sees
    // the latest group state before we try to send them chat lines.
    await _retryPendingMembershipDeliveries(force: force);
    if (!current()) return;
    // Pending acks and read receipts have their own persistent queue
    // too — drain them next so a peer who comes back online sees a fresh
    // batch of receipts for already-delivered messages.
    await _retryPendingAckDeliveries(force: force);
    if (!current()) return;
    // Messages this device carries for contacts, on their own budget so
    // they never hold up this device's own messages.
    unawaited(_drainForwards());
    // Keep retries in order per destination, across direct and group
    // chats. A stalled peer occupies one worker. Only due rows need
    // indexing, and each dispatch still checks the current vault state.
    final direct = <String, List<ChatMessage>>{};
    final grouped = <String, List<(String, ChatMessage)>>{};

    final me = identity;
    if (me == null) return;
    _collectDueTextRows(me, force, direct, grouped);
    if (direct.isEmpty && grouped.isEmpty) return;

    // Cache positions only for this pass. Read the current record after
    // every await, falling back to lookup if the list has been reordered.
    final contactSlots = <String, int>{};
    for (final (index, peer) in _snapshot.contacts.indexed) {
      contactSlots.putIfAbsent(peer.deviceId, () => index);
    }
    ContactRecord? peerFor(String device) {
      final index = contactSlots[device];
      final peers = _snapshot.contacts;
      if (index != null &&
          index < peers.length &&
          peers[index].deviceId == device) {
        return peers[index];
      }
      return _contactByDeviceId(device);
    }

    final groupSlots = <String, int>{};
    if (grouped.isNotEmpty) {
      for (final (index, chat) in _snapshot.groups.indexed) {
        groupSlots.putIfAbsent(chat.groupId, () => index);
      }
    }

    await MessengerController._forEachBounded(
      {...direct.keys, ...grouped.keys},
      (device) async {
        for (final message in direct[device] ?? const <ChatMessage>[]) {
          if (!current()) return;
          final contact = peerFor(device);
          if (contact == null || !contact.canSendOutbound) break;
          if (!_textDue(device, message, message.state, force)) continue;
          final delivered = await _tryDeliverExistingMessage(
            contact: contact,
            message: message,
            background: !force,
          );
          if (!delivered) break;
        }
        final waiting = grouped[device];
        if (waiting == null) return;
        for (final (groupId, message) in waiting) {
          if (!current()) return;
          final slot = groupSlots[groupId];
          final groups = _snapshot.groups;
          final group =
              slot != null &&
                  slot < groups.length &&
                  groups[slot].groupId == groupId
              ? groups[slot]
              : _groupById(groupId);
          if (group == null ||
              !group.hasActiveMember(me.deviceId) ||
              !group.hasActiveMember(device)) {
            continue;
          }
          final state = message.recipientStates[device];
          final contact = _groupMemberContact(group, device, lookup: peerFor);
          if (state == null ||
              contact == null ||
              !contact.canSendOutbound ||
              !_textDue(device, message, state, force)) {
            continue;
          }
          final delivered = await _tryDeliverExistingGroupMessage(
            group: group,
            contact: contact,
            message: message,
            background: !force,
          );
          // Not reachable from here: a member who has it may reach them.
          if (!delivered &&
              current() &&
              !_groupMessagesBeingRecorded.contains(message.id)) {
            _askMemberToPassOn(group, message, device);
          }
        }
      },
    );
  }

  bool _textDue(
    String device,
    ChatMessage row,
    DeliveryState state,
    bool force,
  ) {
    final key = _outboundAttemptKey(device, row.id);
    // Keep the same wall clock used when recording the route attempt.
    final elapsed = DateTime.now().toUtc().difference(
      _outboundAttemptedAt[key] ?? row.createdAt,
    );
    return textRetryDue(
      _receiptState(state),
      attempts: _outboundAttemptCount[key] ?? 0,
      elapsed: elapsed,
      handedOff: () => _routeEvidence.handedOff(key),
      force: force,
    );
  }

  /// Ask at most two members who actually received the message. A target
  /// that already acknowledged it no longer needs a history announcement.
  void _askMemberToPassOn(
    GroupRecord group,
    ChatMessage message,
    String target,
  ) {
    final me = identity;
    if (me == null) return;
    final owner = _directInboxOwner;
    final key = (group.groupId, target);
    final now = _now();
    final last = _passOnAskedAt[key];
    if (last != null && now.difference(last) < const Duration(minutes: 1)) {
      return;
    }

    (GroupRecord, ChatMessage)? waiting() {
      if (_historyInactive ||
          !conestActive ||
          !identical(owner, _directInboxOwner)) {
        return null;
      }
      final current = _groupById(group.groupId);
      if (current == null ||
          current.createdAt != group.createdAt ||
          !current.hasActiveMember(me.deviceId) ||
          !current.hasActiveMember(target)) {
        return null;
      }
      final row = _groupMessageById(group.groupId, message.id);
      if (row == null ||
          !row.outbound ||
          row.deleted ||
          row.senderDeviceId != me.deviceId ||
          row.createdAt != message.createdAt ||
          row.recipientStates[target]?.awaitsRecipientAck != true) {
        return null;
      }
      return (current, row);
    }

    bool assistedBy((GroupRecord, ChatMessage) current, String device) {
      final state = current.$2.recipientStates[device];
      return state != null &&
          planTextRetry(_receiptState(state)) == TextRetry.assist &&
          current.$1.hasActiveMember(device);
    }

    final current = waiting();
    if (current == null) return;
    final helpers = <String>[];
    for (final device in current.$2.recipientStates.keys) {
      if (device != me.deviceId &&
          device != target &&
          assistedBy(current, device)) {
        helpers.add(device);
        if (helpers.length == 2) break;
      }
    }
    if (helpers.isEmpty) return;
    _passOnAskedAt.remove(key);
    if (_passOnAskedAt.length >= 1024) {
      _passOnAskedAt.remove(_passOnAskedAt.keys.first);
    }
    _passOnAskedAt[key] = now;
    unawaited(() async {
      try {
        final heads = await _groupHistory.authorHeads(group.groupId, [
          me.deviceId,
        ]);
        for (final helper in helpers) {
          final live = waiting();
          if (live == null) return;
          if (!assistedBy(live, helper)) continue;
          await _groupHistory.announceChange(
            group.groupId,
            helper,
            heads: heads,
            passTo: [target],
          );
        }
      } catch (error) {
        if (!_disposed && identical(owner, _directInboxOwner)) {
          appendDebugLog('Asking to pass on waiting: $error');
        }
      }
    }());
  }

  _DuplicateKey _duplicateKey(RelayEnvelope envelope) =>
      (envelope.senderDeviceId, envelope.conversationId, envelope.messageId);

  void _recordDuplicate(_DuplicateKey key, DateTime now) {
    _duplicateAckedAt.remove(key);
    while (_duplicateAckedAt.length >= 1024) {
      _duplicateAckedAt.remove(_duplicateAckedAt.keys.first);
    }
    _duplicateAckedAt[key] = now;
  }

  /// Only replay a membership receipt for an authenticated update that
  /// the device still holds. A re-encrypted update needs the full handler.
  Future<bool> _reackIdenticalMembership(RelayEnvelope envelope) async {
    if (_snapshot.seenMessageDigests[envelope.messageId] !=
        MessengerController._envelopeDigest(envelope)) {
      return false;
    }
    final group = _groupById(envelope.conversationId);
    final sender = group == null
        ? null
        : _groupMemberContact(group, envelope.senderDeviceId);
    if (group == null ||
        sender == null ||
        !sender.canSendOutbound ||
        sender.accountId != envelope.senderAccountId ||
        !_directInboxCurrent(_directInboxOwner, envelope)) {
      return true;
    }
    final key = _duplicateKey(envelope);
    final now = _now();
    final last = _duplicateAckedAt[key];
    if (planDuplicateReceipt(
          sinceLast: last == null ? null : now.difference(last),
        ) ==
        DuplicateReceipt.send) {
      _recordDuplicate(key, now);
      await _sendGroupMembershipAck(envelope, group: group, sender: sender);
    }
    return true;
  }

  // A seen ID alone is insufficient. Legacy IDs also include envelopes
  // discarded by ingress policy. A removed group cannot fall back to direct.
  ContactRecord? _receiptSender(
    Object owner,
    RelayEnvelope envelope, [
    ContactRecord? expected,
  ]) {
    if (!conestActive || !_directInboxCurrent(owner, envelope)) return null;
    final ContactRecord? contact;
    final ChatMessage? row;
    final device = envelope.senderDeviceId;
    if (envelope.kind == 'group_message') {
      final group = _groupById(envelope.conversationId);
      if (group == null ||
          !group.hasActiveMember(envelope.recipientDeviceId) ||
          !group.hasActiveMember(device)) {
        return null;
      }
      contact = _groupMemberContact(group, device);
      row = _groupMessageById(group.groupId, envelope.messageId);
    } else if (envelope.kind == 'direct_message') {
      contact = _contactByDeviceId(device);
      if (contact == null || contact.ownDevice || contact.pendingVerification) {
        return null;
      }
      if (contact.accountAnchorDeviceId case final anchorId?) {
        final anchor = _contactByDeviceId(anchorId);
        if (anchor == null ||
            anchor.pendingVerification ||
            anchor.isArchived ||
            anchor.accountRevokedDeviceIds.contains(device)) {
          return null;
        }
      }
      final chat = _chatIdFor(contact);
      final (held, conflict) = _directCopyRow(chat, envelope);
      if (conflict ||
          held == null ||
          _locallyDeletedMessageIds.contains(envelope.messageId) ||
          _directDeleted(chat, device, envelope.messageId)) {
        return null;
      }
      row = held;
    } else {
      return null;
    }
    if (contact == null ||
        !contact.canSendOutbound ||
        contact.accountId != envelope.senderAccountId ||
        (expected != null && !expected.sameRecipientAs(contact)) ||
        row == null ||
        row.outbound ||
        row.deleted ||
        row.senderDeviceId != device ||
        row.conversationId != envelope.conversationId) {
      return null;
    }
    return contact;
  }

  Future<void> _replayAckForSeenEnvelope(RelayEnvelope envelope) async {
    final owner = _directInboxOwner;
    var contact = _receiptSender(owner, envelope);
    if (contact == null) return;
    final id = envelope.messageId;
    final sameBytes =
        _snapshot.seenMessageDigests[id] ==
        MessengerController._envelopeDigest(envelope);
    try {
      if (!sameBytes) {
        // Old senders may re-encrypt retries. An identical copy already
        // spent its key and must never trigger decryption or session repair.
        await _crypto.decryptMessage(
          contact: contact,
          envelope: envelope,
          reportFailure: false,
        );
        contact = _receiptSender(owner, envelope, contact);
        if (contact == null) return;
      }
      final key = _duplicateKey(envelope);
      final last = sameBytes ? _duplicateAckedAt[key] : null;
      final now = _now();
      final route = _ingressRoute;
      final arrivals = _arrivals[key];
      final unreported =
          route != null && !(arrivals?.acked.contains(route) ?? false);
      final newCopy =
          unreported &&
          arrivals != null &&
          arrivals.acked.isNotEmpty &&
          !arrivals.arrived.containsKey(route);
      final plan = planDuplicateReceipt(
        sinceLast: last == null ? null : now.difference(last),
        unreported: unreported,
        newCopy: newCopy,
        pending: _routeReceiptTimers.containsKey(key),
        timers: _routeReceiptTimers.length,
        saver:
            newCopy &&
            _energyPolicy.modeFor(_networkCostClass) == EnergyMode.saver,
      );
      if (plan == DuplicateReceipt.hold) return;
      if (sameBytes) _recordDuplicate(key, now);
      if (newCopy && _noteArrival(key)) _traceArrival(contact, envelope);
      if (plan == DuplicateReceipt.pending) return;
      if (plan == DuplicateReceipt.send) {
        await _sendAck(contact: contact, envelope: envelope);
        return;
      }
      _scheduleRouteReceipt(owner, key, contact, envelope, plan);
    } catch (_) {
      // The next duplicate can still confirm delivery.
    }
  }

  void _scheduleRouteReceipt(
    Object owner,
    _DuplicateKey key,
    ContactRecord contact,
    RelayEnvelope envelope,
    DuplicateReceipt plan,
  ) {
    final wait = plan == DuplicateReceipt.saver
        ? const Duration(seconds: 3)
        : const Duration(seconds: 1);
    late final Timer timer;
    timer = Timer(wait, () {
      if (!identical(_routeReceiptTimers[key], timer)) return;
      _routeReceiptTimers.remove(key);
      final live = _receiptSender(owner, envelope, contact);
      if (live == null) return;
      unawaited(
        _sendAck(contact: live, envelope: envelope).catchError((Object _) {}),
      );
    });
    _routeReceiptTimers[key] = timer;
  }

  void _retireTextRetries() {
    for (final timer in _routeReceiptTimers.values) {
      timer.cancel();
    }
    _routeReceiptTimers.clear();
    _duplicateAckedAt.clear();
    _passOnAskedAt.clear();
    _arrivals.clear();
    _routeEvidence.reset();
    _outboundAttemptCount.clear();
    _outboundAttemptedAt.clear();
    _copyStates.clear();
    _envelopeOutbox.clear();
  }
}

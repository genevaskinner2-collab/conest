part of 'messenger_controller.dart';

extension _ConversationTrace on MessengerController {
  _DuplicateKey _arrivalKey(PendingAckDelivery entry) =>
      (entry.targetDeviceId, entry.conversationId, entry.acknowledgedMessageId);

  /// Records that the sender of [envelope] is owed a receipt, and hands it
  /// to [_receiptQueue]; it does not wait for the send. A carrier send waits
  /// for its turn in the account's limiter, and the handlers that call this
  /// run inside the processing of incoming messages, one batch at a time.
  /// The obligation is persisted with the vault (the pending queue), so a
  /// crash before the send loses nothing.
  Future<void> _sendAck({
    required ContactRecord contact,
    required RelayEnvelope envelope,
  }) async {
    // Every route a copy of the message came by, so the sender knows which
    // of the routes it used work.
    final isMessage =
        envelope.kind == 'direct_message' || envelope.kind == 'group_message';
    if (isMessage) messageReceiptsSent++;
    final key = _duplicateKey(envelope);
    if (isMessage && _noteArrival(key)) {
      _traceArrival(contact, envelope);
    }
    final arrivals = isMessage ? _arrivals[key] : null;
    arrivals?.acked.addAll(arrivals.arrived.keys);
    // A copy of a message whose receipt is still waiting to go out (behind
    // a limiter, say) adds nothing: that receipt covers it.
    final waiting = _snapshot.pendingAckDeliveries
        .where(
          (entry) =>
              entry.kind == PendingAckKind.delivered &&
              entry.targetDeviceId == contact.deviceId &&
              entry.conversationId == envelope.conversationId &&
              entry.acknowledgedMessageId == envelope.messageId &&
              (entry.attempts <= 1 ||
                  _receiptsInFlight.contains(
                    MessengerController._receiptKey(entry),
                  )),
        )
        .firstOrNull;
    if (waiting != null) {
      // One already built and on its way names the routes known when it
      // was built: a copy that came by another route since gets a receipt
      // of its own once that one is done.
      if (arrivals != null &&
          _receiptsInFlight.contains(
            MessengerController._receiptKey(waiting),
          )) {
        // Event-driven: when that receipt is done, the routes it did not
        // name get one of their own (see [_sendQueuedReceipts]).
        if (_routeReceiptAfterFlight.length < 256) {
          _routeReceiptAfterFlight.add(key);
        }
      }
      return;
    }
    // The answer to a call signal or a file offer is not for a message and
    // is not held up behind bulk receipts.
    if (!isMessage) {
      final mine = _urgentReceiptKeys.where((k) => k.$1 == contact.deviceId);
      if (mine.length >= 64) _urgentReceiptKeys.remove(mine.first);
      _urgentReceiptKeys.add(key);
    }
    _enqueuePendingAckDelivery(
      PendingAckDelivery(
        targetDeviceId: contact.deviceId,
        acknowledgedMessageId: envelope.messageId,
        conversationId: envelope.conversationId,
        kind: PendingAckKind.delivered,
        lastAttemptedAt: _now(),
        attempts: 1,
      ),
    );
    _scheduleReceiptSend(
      contact.deviceId,
      envelope.conversationId,
      urgent: !isMessage,
      groupFile: envelope.kind == 'group_file',
    );
  }

  /// Copies by a new route arrived while [sent] was on its way: a receipt
  /// that names the routes it missed is queued for each such message.
  void _sendRouteFollowUps(
    List<PendingAckDelivery> sent,
    String conversationId,
  ) {
    var any = false;
    for (final entry in sent) {
      final id = entry.acknowledgedMessageId;
      final key = _arrivalKey(entry);
      if (!_routeReceiptAfterFlight.remove(key)) continue;
      final named = _receiptRoutesNamed[key];
      final arrivals = _arrivals[key];
      if (arrivals == null ||
          !arrivals.arrived.keys.any(
            (route) => !(named?.contains(route.name) ?? false),
          )) {
        continue;
      }
      _enqueuePendingAckDelivery(
        PendingAckDelivery(
          targetDeviceId: entry.targetDeviceId,
          acknowledgedMessageId: id,
          conversationId: conversationId,
          kind: PendingAckKind.delivered,
          lastAttemptedAt: _now(),
          attempts: 1,
        ),
      );
      any = true;
    }
    if (any) {
      _scheduleReceiptSend(sent.first.targetDeviceId, conversationId);
    }
  }

  /// Records on the message that [route] took it (to [deviceId], in a
  /// group).
  void _traceOutbound(
    String deviceId,
    String messageId,
    _DeliveryRoute route, {
    GroupRecord? group,
  }) {
    final messageRoute = route.messageRoute;
    if (messageRoute == null) return;
    _traceMessage(
      deviceId,
      messageId,
      RouteTrace(
        route: messageRoute,
        mark: route.path == TransportPathKind.storeForward
            ? MessageRouteMark.stored
            : MessageRouteMark.sent,
        at: _now().toUtc(),
        deviceId: group == null ? null : deviceId,
      ),
      group: group,
    );
  }

  void _traceMessage(
    String chatId,
    String messageId,
    RouteTrace trace, {
    GroupRecord? group,
    String? incomingSender,
  }) {
    final message = group == null
        ? _messageById(chatId, messageId)
        : _groupMessageById(group.groupId, messageId);
    if (message == null ||
        (incomingSender != null &&
            (message.outbound || message.senderDeviceId != incomingSender))) {
      return;
    }
    final traced = message.tracedWith(trace);
    if (_sameTrace(traced, message.routeTrace)) return;
    _writeTrace(chatId, group, message, message.copyWith(routeTrace: traced));
  }

  /// A receipt only changes delivery metadata. Never append an obsolete
  /// row or reorder a tied conversation to record a route observation.
  void _writeTrace(
    String chatId,
    GroupRecord? group,
    ChatMessage original,
    ChatMessage updated,
  ) {
    if (group != null && _groupChatHidden(group.groupId)) return;
    if (group == null &&
        !original.outbound &&
        _directDeleted(chatId, original.senderDeviceId, original.id)) {
      return;
    }
    final index = _snapshot.conversations.indexWhere(
      (chat) => group == null
          ? chat.kind == ConversationKind.direct && chat.peerDeviceId == chatId
          : chat.kind == ConversationKind.group && chat.id == group.groupId,
    );
    if (index < 0) return;
    _applyReceiptRows(index, original.id, (row, _) {
      if (!identical(row, original)) return row;
      _carrySendingTextRow(original, updated);
      return updated;
    });
  }

  static bool _sameTrace(List<RouteTrace> left, List<RouteTrace> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (!identical(left[index], right[index])) return false;
    }
    return true;
  }

  static const int _maxArrivals = 2048;

  /// Notes that [key] (authenticated) came by the route this batch
  /// arrived on; true when that route is new for it.
  bool _noteArrival(_DuplicateKey key) {
    final route = _ingressRoute;
    if (route == null) return false;
    var entry = _arrivals.remove(key);
    entry ??= (arrived: <MessageRoute, DateTime>{}, acked: <MessageRoute>{});
    _arrivals[key] = entry;
    while (_arrivals.length > _maxArrivals) {
      _arrivals.remove(_arrivals.keys.first);
    }
    if (entry.arrived.containsKey(route)) return false;
    entry.arrived[route] = _now().toUtc();
    return true;
  }

  /// Shows on the incoming message that a copy came by this batch's route.
  void _traceArrival(ContactRecord contact, RelayEnvelope envelope) {
    final route = _ingressRoute;
    if (route == null) return;
    final group = envelope.kind == 'group_message'
        ? _groupById(envelope.conversationId)
        : null;
    if (envelope.kind == 'group_message' && group == null) return;
    _traceMessage(
      _chatIdFor(contact),
      envelope.messageId,
      RouteTrace(
        route: route,
        mark: MessageRouteMark.confirmed,
        at: _now().toUtc(),
      ),
      group: group,
      incomingSender: envelope.senderDeviceId,
    );
  }
}

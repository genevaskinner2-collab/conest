part of 'messenger_controller.dart';

// An inbox generation owns only ordinal summaries of its immutable chats.
// Retiring the profile also retires its summaries, even on snapshot reuse.
final _noticeTails = Expando<NotificationTailIndex>();

extension _ConversationNotices on MessengerController {
  void _showInboundMessageNotification({
    required ContactRecord contact,
    required String body,
  }) => _showInboundNotice(contact, body);

  void _showInboundGroupNotification({
    required GroupRecord group,
    required ContactRecord sender,
    required String body,
    String? replyToDeviceId,
  }) => _showInboundNotice(
    sender,
    body,
    group: group,
    replyToDeviceId: replyToDeviceId,
  );

  void _showInboundNotice(
    ContactRecord sender,
    String body, {
    GroupRecord? group,
    String? replyToDeviceId,
  }) {
    final owner = _directInboxOwner;
    final me = identity;
    if (_disposed || me == null || !conestActive) return;
    final chat = group == null
        ? _conversationFor(sender.deviceId)
        : _groupConversation(group.groupId);
    final now = _now();
    if (_disposed ||
        !identical(owner, _directInboxOwner) ||
        !identical(me, identity)) {
      return;
    }
    final content = notificationContent(
      enabled: me.notificationsEnabled,
      muted: chat.mutedAt(now),
      focused: _notificationWhileInFront,
      group: group != null,
      mentionsOnly: chat.mentionsOnly,
      mentioned:
          group != null &&
          chat.mentionsOnly &&
          mentionsMe(
            body: body,
            myName: me.displayName,
            replyToMe: replyToDeviceId == me.deviceId,
          ),
      preview: me.notificationPreview.index,
    );
    if (content == NotificationContent.skip) return;
    final labels = _notificationLabels;
    final full = content == NotificationContent.full;
    final hidden = content == NotificationContent.generic;
    // A reduced preview never builds a list of message bodies.
    final tail = _noticeTail(chat);
    final recent = !full
        ? const <({String sender, String body, int timestampMs})>[]
        : group == null
        ? _contactNoticeLines(sender, tail.rows, body)
        : [
            for (final m in tail.rows)
              (
                sender: _groupSenderAliasFor(group, m.senderDeviceId),
                body: m.body,
                timestampMs: m.createdAt.millisecondsSinceEpoch,
              ),
          ];
    final through = tail.rows.lastOrNull;
    final id = group?.groupId ?? _crypto.conversationIdFor(sender.deviceId);
    _shownNoticeBoundaries.remove(id);
    if (through != null) {
      // Only a matching action can dismiss this notice when other rows
      // remain unread. Eviction simply disables that early dismissal.
      if (_shownNoticeBoundaries.length >= 128) {
        _shownNoticeBoundaries.remove(_shownNoticeBoundaries.keys.first);
      }
      _shownNoticeBoundaries[id] = through.id;
    }
    unawaited(
      _platformBridge.showMessageNotification(
        title: hidden ? 'Conest' : group?.title ?? sender.alias,
        body: full
            ? (group == null ? body : '${sender.alias}: $body')
            : group != null && !hidden
            ? labels.notificationNewMessageFrom(sender.alias)
            : labels.notificationNewMessage,
        conversationId: id,
        senderName: hidden ? 'Conest' : sender.alias,
        selfName: me.displayName,
        recentMessages: recent,
        replyLabel: labels.notificationReply,
        markReadLabel: labels.notificationMarkRead,
        throughMessageId: through?.id,
        silent: me.quietHours.quietAt(now.toLocal()),
        group: group != null,
      ),
    );
  }

  NotificationTail<ChatMessage> _noticeTail(ConversationRecord chat) {
    final group = chat.kind == ConversationKind.group;
    final selected = notificationTail(
      chat.messages,
      (item) => (
        created: item.createdAt.microsecondsSinceEpoch,
        lamport:
            group &&
                item.groupHistoryAuthorDeviceId != null &&
                item.groupHistorySequence != null &&
                item.groupHistoryEventId != null
            ? item.groupHistoryLamport
            : null,
        outbound: item.outbound,
        visible: MessengerController._isRenderableMessage(item),
      ),
      group: group,
      index: _hasImmutableHistory(chat)
          ? _noticeTails[_directInboxOwner] ??= NotificationTailIndex()
          : null,
    );
    if (selected != null) return selected;
    final ordered = _chatPreviews.ordered(chat);
    final rows = ordered.reversed.where((m) => !m.outbound).take(5).toList();
    return (
      through: rows.firstOrNull,
      rows: rows.reversed.toList(growable: false),
    );
  }

  List<({String sender, String body, int timestampMs})>
  _recentInboundLinesForContact(
    ContactRecord contact, {
    required String defaultBody,
  }) => _contactNoticeLines(
    contact,
    _noticeTail(_conversationFor(contact.deviceId)).rows,
    defaultBody,
  );

  List<({String sender, String body, int timestampMs})> _contactNoticeLines(
    ContactRecord contact,
    List<ChatMessage> tail,
    String defaultBody,
  ) => [
    if (tail.isEmpty)
      (
        sender: contact.alias,
        body: defaultBody,
        timestampMs: DateTime.now().toUtc().millisecondsSinceEpoch,
      ),
    for (final m in tail)
      (
        sender: contact.alias,
        body: m.body,
        timestampMs: m.createdAt.millisecondsSinceEpoch,
      ),
  ];
}

extension _ConversationNoticeActions on MessengerController {
  ({ContactRecord? contact, GroupRecord? group})? _resolveNoticeChat(
    String id,
  ) {
    if (_historyInactive || identity == null || !conestActive) return null;
    final group = _groupById(id);
    if (group?.localRemovedAt != null) return null;
    ContactRecord? peer;
    for (final contact in _snapshot.contacts) {
      if (contact.isHiddenDevice ||
          _crypto.conversationIdFor(contact.deviceId) != id) {
        continue;
      }
      // A platform chat id has no kind tag. Never guess between two
      // destinations (including a group and a direct chat with the same id).
      if (group != null || peer != null) return null;
      peer = contact;
    }
    if (peer == null && group == null) return null;
    return (contact: peer, group: group);
  }

  Future<void> _runNotificationActionsFromBeforeStart() async {
    final owner = appModeOwner;
    final early = _notificationActionsBeforeReady.toList(growable: false);
    _notificationActionsBeforeReady.clear();
    try {
      final native = await _platformBridge.takePendingNotificationActions();
      if (owner == null || !identical(owner, appModeOwner)) return;
      if (_discardPendingNotificationActions) {
        _discardPendingNotificationActions = false;
        return;
      }
      // Both queues have a 32-event limit. Preserve their order and let a
      // reset retire the remainder even during the last pending send.
      for (final action in early.followedBy(native.take(32))) {
        if (!identical(owner, appModeOwner)) break;
        await _handleNotificationAction(action, finish: false);
      }
    } finally {
      await _platformBridge.notificationActionsDone();
    }
  }

  Future<void> _handleNotificationAction(
    NotificationAction action, {
    bool finish = true,
  }) async {
    final request = switch (action.action) {
      PlatformBridge.notificationReply => NoticeRequest.reply,
      PlatformBridge.notificationMarkRead => NoticeRequest.mark,
      'callAnswer' => NoticeRequest.answer,
      'callDecline' => NoticeRequest.decline,
      _ => NoticeRequest.unknown,
    };
    final owner = appModeOwner;
    final me = identity;
    bool active() =>
        _ready &&
        me != null &&
        conestActive &&
        identical(owner, _openedVaultGeneration) &&
        _composeOwner(owner, me);
    final opening = !_ready && owner != null && !_historyInactive;
    final message =
        request == NoticeRequest.reply || request == NoticeRequest.mark;
    final chat = active() && message
        ? _resolveNoticeChat(action.conversationId)
        : null;
    final group = chat?.group;
    final peer = chat?.contact;
    final text = request == NoticeRequest.reply
        ? action.text?.trim() ?? ''
        : '';
    final edge = action.throughMessageId;
    final bounded = edge != null && edge.isNotEmpty;
    // Capture the exact row before a reply yields, never a later revision.
    final shown = !bounded
        ? null
        : peer != null
        ? _messageById(peer.deviceId, edge)
        : group != null
        ? _groupMessageById(group.groupId, edge)
        : null;
    final call = _voiceCallService?.active;
    var sent = false;
    NoticeAction plan({bool failed = false}) => noticeAction(
      request,
      current: active(),
      preview:
          identity?.notificationPreview.index ??
          NotificationPreview.hidden.index,
      opening: opening,
      replay: !finish,
      queued: _notificationActionsBeforeReady.length,
      target: chat != null,
      visible:
          shown != null &&
          !shown.outbound &&
          MessengerController._isRenderableMessage(shown),
      typed: text.isNotEmpty,
      ringing:
          action.conversationId == 'conest-call' &&
          call != null &&
          !call.outgoing &&
          call.state == VoiceCallState.ringing,
      failed: failed,
      sent: sent,
      bounded: bounded,
    );
    var decision = plan();
    if (decision == NoticeAction.queue) {
      _notificationActionsBeforeReady.add(action);
      return;
    }

    try {
      try {
        if (decision == NoticeAction.answer) {
          await acceptVoiceCall();
          return;
        }
        if (decision == NoticeAction.decline) {
          await rejectVoiceCall();
          return;
        }
        if (decision == NoticeAction.reply) {
          if (group != null) {
            await sendGroupMessage(groupId: group.groupId, body: text);
          } else if (peer != null) {
            await sendMessage(contact: peer, body: text);
          } else {
            return;
          }
          sent = true;
          decision = plan();
        }
        if (decision == NoticeAction.mark && shown != null) {
          if (group != null) {
            final live = _groupById(group.groupId);
            if (live == null ||
                live.createdAt != group.createdAt ||
                live.membershipVersion != group.membershipVersion) {
              return;
            }
            await _markDisplayedRead(
              group.groupId,
              shown: shown,
              group: true,
              fromNotice: true,
            );
          } else if (peer != null && _composePeer(peer) != null) {
            await _markDisplayedRead(
              peer.deviceId,
              shown: shown,
              fromNotice: true,
            );
          }
        }
      } catch (error) {
        if (!active()) return;
        appendDebugLog('Notification ${action.action} failed: $error');
        // If only marking read failed, do not report an already sent reply
        // as unsent. Reload preview settings after every asynchronous wait.
        decision = plan(failed: true);
      }
      if (decision == NoticeAction.failedFull ||
          decision == NoticeAction.failedSender ||
          decision == NoticeAction.failedHidden) {
        if (!active()) return;
        _shownNoticeBoundaries.remove(action.conversationId);
        await _platformBridge.showMessageNotification(
          title: decision == NoticeAction.failedHidden
              ? 'Conest'
              : group?.title ?? peer?.alias ?? 'Conest',
          body: decision == NoticeAction.failedFull
              ? _notificationLabels.notificationReplyNotSent(text)
              : _notificationLabels.notificationReplyNotSentPlain,
          conversationId: action.conversationId,
        );
      }
    } finally {
      if (finish) await _platformBridge.notificationActionsDone();
    }
  }
}

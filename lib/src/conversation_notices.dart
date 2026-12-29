part of 'messenger_controller.dart';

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
    final tail = full ? _noticeTail(chat) : null;
    final recent = tail == null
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
    final through = tail == null ? _newestInbound(chat.messages) : tail.through;
    unawaited(
      _platformBridge.showMessageNotification(
        title: hidden ? 'Conest' : group?.title ?? sender.alias,
        body: full
            ? (group == null ? body : '${sender.alias}: $body')
            : group != null && !hidden
            ? labels.notificationNewMessageFrom(sender.alias)
            : labels.notificationNewMessage,
        conversationId:
            group?.groupId ?? _crypto.conversationIdFor(sender.deviceId),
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
    );
    if (selected != null) return selected;
    final ordered = MessengerController._orderedMessages(chat);
    final rows = ordered.reversed.where((m) => !m.outbound).take(5).toList();
    return (
      through: _newestInbound(chat.messages),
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

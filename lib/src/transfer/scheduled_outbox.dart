import '../models.dart';
import 'scheduled_handoff.dart';

/// Transient view of a single authenticated snapshot. Only interrupted
/// schedules are indexed. No conversation or transfer list survives a turn.
final class ScheduledEvidence {
  ScheduledEvidence(this.entry, this.localDeviceId);

  final ScheduledMessage entry;
  final String? localDeviceId;
  ChatMessage? _message;
  TransferSession? _session;
  bool _ambiguous = false;

  ChatMessage? get message => _message;
  TransferSession? get session => _session;

  bool get _group => entry.conversationKind == ConversationKind.group.name;
  String? get _messageId => _group && entry.attachmentPath != null
      ? entry.outgoingMessageId
      : entry.id;

  static Map<ScheduledMessage, ScheduledEvidence> collect(
    VaultSnapshot source,
  ) {
    final pending = <ScheduledMessage, ScheduledEvidence>{};
    final chats = <(String, String), Map<String, ScheduledEvidence>>{};
    final files = <(String, String), ScheduledEvidence>{};
    for (final entry in source.scheduledMessages) {
      if (entry.state != ScheduledMessageState.sending) continue;
      final evidence = ScheduledEvidence(entry, source.identity?.deviceId);
      pending[entry] = evidence;
      final id = evidence._messageId;
      if (id == null) continue;
      final chat = chats[(entry.conversationKind, entry.conversationId)] ??= {};
      final prior = chat[id];
      if (prior != null) {
        prior._ambiguous = evidence._ambiguous = true;
        continue;
      }
      chat[id] = evidence;
      if (!evidence._group && entry.attachmentPath != null) {
        files[(entry.conversationId, id)] = evidence;
      }
    }
    if (chats.isNotEmpty) {
      for (final chat in source.conversations) {
        final id = chat.kind == ConversationKind.direct
            ? chat.peerDeviceId
            : chat.id;
        final wanted = chats[(chat.kind.name, id)];
        if (wanted == null) continue;
        for (final row in chat.messages) {
          final item = wanted[row.id];
          if (item == null) continue;
          if (item._message != null) item._ambiguous = true;
          item._message = row;
        }
      }
    }
    if (files.isNotEmpty) {
      for (final transfer in source.transferSessions) {
        if (transfer.direction != TransferDirection.outbound ||
            transfer.peerDeviceIds.length != 1) {
          continue;
        }
        final item = files[(transfer.peerDeviceIds.single, transfer.messageId)];
        if (item == null) continue;
        // An explicitly retried schedule may still have the canceled
        // session from its first attempt. Only the current file can match.
        final file = item._message?.attachment;
        if (file != null &&
            file.id != transfer.id &&
            transfer.state == TransferState.canceled) {
          continue;
        }
        if (item._session != null) item._ambiguous = true;
        item._session = transfer;
      }
    }
    return pending;
  }

  ScheduledPayload get _payload {
    if (entry.attachmentPath == null) return ScheduledPayload.text;
    if (_group) return ScheduledPayload.group;
    return entry.conversationId == localDeviceId
        ? ScheduledPayload.saved
        : ScheduledPayload.direct;
  }

  ScheduledRow _row(ChatMessage? row) {
    if (_ambiguous) return ScheduledRow.conflict;
    if (row == null) return ScheduledRow.absent;
    if (!row.outbound ||
        row.id != _messageId ||
        row.recipientDeviceId != entry.conversationId ||
        (localDeviceId != null && row.senderDeviceId != localDeviceId)) {
      return ScheduledRow.conflict;
    }
    if (row.deleted ||
        row.state == DeliveryState.canceled ||
        row.state == DeliveryState.failed) {
      return ScheduledRow.stopped;
    }
    if (row.groupFile != null) return ScheduledRow.manifest;
    if (row.attachment == null) return ScheduledRow.text;
    return row.state == DeliveryState.delivered ||
            row.state == DeliveryState.read
        ? ScheduledRow.deliveredFile
        : ScheduledRow.file;
  }

  ScheduledTransfer _transfer(ChatMessage? row, TransferSession? transfer) {
    if (transfer == null) return ScheduledTransfer.absent;
    if (transfer.direction != TransferDirection.outbound ||
        transfer.messageId != entry.id ||
        transfer.peerDeviceIds.length != 1 ||
        transfer.peerDeviceIds.single != entry.conversationId ||
        transfer.id != row?.attachment?.id ||
        transfer.attachment.fileHashBase64 != row?.attachment?.fileHashBase64) {
      return ScheduledTransfer.conflict;
    }
    return switch (transfer.state) {
      TransferState.preparing => ScheduledTransfer.preparing,
      TransferState.failed ||
      TransferState.canceled => ScheduledTransfer.stopped,
      _ => ScheduledTransfer.queued,
    };
  }

  ScheduledRecovery get recovery => resolve(_message, _session);

  ScheduledRecovery resolve(
    ChatMessage? row,
    TransferSession? transfer, {
    bool consistent = true,
  }) => ScheduledHandoff.resolve(
    _payload,
    _row(row),
    consistent ? _transfer(row, transfer) : ScheduledTransfer.conflict,
  );
}

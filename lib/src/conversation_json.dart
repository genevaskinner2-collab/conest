import 'dart:convert';
import 'dart:typed_data';

import 'conversation_wire.dart';
import 'models.dart';

/// The native writer handles the deployed text row, including optional
/// route and delivery evidence. Nested payloads retain their own codecs.
abstract final class ConversationJson {
  static bool _stable(DateTime? at) => at == null || at.runtimeType == DateTime;

  static T? _write<T>(
    ChatMessage row,
    bool sync,
    T Function(Uint8List bytes, int quoted) consume,
  ) {
    if (!nativeConversationJson ||
        row.runtimeType != ChatMessage ||
        row.body.length > 32768 ||
        row.attachment != null ||
        row.groupFile != null ||
        row.poll != null ||
        row.pollVote != null ||
        row.pollClosed ||
        row.pollClosedCheckpoint.isNotEmpty ||
        row.reactions.isNotEmpty ||
        row.reactionClocks.isNotEmpty ||
        row.linkPreview != null ||
        row.recipientStates.length > 256 ||
        row.routeTrace.length > 64 ||
        row.recipientReadAt.length > 256 ||
        !_stable(row.createdAt) ||
        !_stable(row.receivedAt) ||
        !_stable(row.editedAt)) {
      return null;
    }
    for (final trace in row.routeTrace) {
      if (trace.runtimeType != RouteTrace ||
          !_stable(trace.at) ||
          !_stable(trace.signedAt) ||
          !_stable(trace.observedAt)) {
        return null;
      }
    }
    if (!row.recipientReadAt.values.every(_stable)) return null;
    return writeConversationJson([
      (row.outbound ? 1 : 0) |
          (row.untrusted ? 2 : 0) |
          (row.deleted ? 4 : 0) |
          (row.groupHistoryClaimed ? 8 : 0) |
          (sync ? 16 : 0),
      row.id,
      row.conversationId,
      row.senderDeviceId,
      row.recipientDeviceId,
      row.body,
      row.state.name,
      row.createdAt.toIso8601String(),
      row.senderDisplayName,
      row.editedAt?.toIso8601String(),
      sync ? null : row.editClock,
      row.receivedAt?.toIso8601String(),
      row.replyToMessageId,
      row.replySnippet,
      row.replySenderDeviceId,
      row.replySenderDisplayName,
      row.groupHistoryLamport?.toString(),
      row.groupHistoryAuthorDeviceId,
      row.groupHistorySequence?.toString(),
      row.groupHistoryEventId,
      row.albumId,
      row.transportKind?.name,
      row.transportPath?.name,
      row.transportDetail,
      row.route?.name,
      row.recipientStates.length,
      for (final entry in row.recipientStates.entries) ...[
        entry.key,
        entry.value.name,
      ],
      row.routeTrace.length,
      for (final trace in row.routeTrace) ...[
        trace.route.name,
        trace.mark.name,
        trace.at.toUtc().toIso8601String(),
        trace.signedAt?.toUtc().toIso8601String(),
        trace.observedAt?.toUtc().toIso8601String(),
        trace.receiptDeviceId,
        trace.deviceId,
        trace.bytes?.toString(),
      ],
      row.recipientReadAt.length,
      for (final entry in row.recipientReadAt.entries) ...[
        entry.key,
        entry.value.toIso8601String(),
      ],
    ], consume);
  }

  /// Legacy fallback leaves the nested length lazy for oversized rows.
  static ({String json, int? quotedBytes}) sync(ChatMessage row) =>
      _write(
        row,
        true,
        (bytes, quoted) => (json: utf8.decode(bytes), quotedBytes: quoted),
      ) ??
      (json: jsonEncode(row.toJson(forSync: true)), quotedBytes: null);

  /// The append planner has already frozen membership, omitted deleted
  /// Saved rows and verified the selected list's exact SDK/model types.
  /// Only replace its complete-encode path. Unsupported values are encoded
  /// at their original position, once, without retrying custom getters.
  static Uint8List snapshot(Map<String, dynamic> root, int selected) {
    if (!nativeConversationJson) return utf8.encode(jsonEncode(root));
    final result = BytesBuilder(copy: true);
    void ordinary(Object? value) => result.add(utf8.encode(jsonEncode(value)));
    void object(
      Map<String, dynamic> fields,
      String special,
      void Function(Object?) write,
    ) {
      result.addByte(123);
      var first = true;
      for (final field in fields.entries) {
        if (!first) result.addByte(44);
        first = false;
        ordinary(field.key);
        result.addByte(58);
        if (field.key == special) {
          write(field.value);
        } else {
          ordinary(field.value);
        }
      }
      result.addByte(125);
    }

    void messages(Object? value) {
      final rows = value as List;
      result.addByte(91);
      for (var i = 0; i < rows.length; i++) {
        if (i != 0) result.addByte(44);
        final row = rows[i];
        if (row is! ChatMessage) {
          ordinary(row);
          continue;
        }
        final written = _write(row, false, (bytes, _) {
          result.add(bytes);
          return true;
        });
        if (written != true) ordinary(row);
      }
      result.addByte(93);
    }

    try {
      object(root, 'conversations', (value) {
        final chats = value as List;
        result.addByte(91);
        for (var i = 0; i < chats.length; i++) {
          if (i != 0) result.addByte(44);
          if (i == selected) {
            object(chats[i] as Map<String, dynamic>, 'messages', messages);
          } else {
            ordinary(chats[i]);
          }
        }
        result.addByte(93);
      });
      return result.takeBytes();
    } catch (_) {
      final partial = result.takeBytes();
      partial.fillRange(0, partial.length, 0);
      rethrow;
    }
  }
}

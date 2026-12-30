import '../matrix_service.dart';
import '../matrix_timeline.dart';
import 'message_action.dart';

/// Mirrors the Matrix room menu and inline media controls. Recompute before
/// dispatch: the message may have been redacted while a menu was open.
/// This lookup never marks a room read or requests verification or media.
Set<MessageAction> matrixMessageActions(
  MatrixClientService client,
  String roomId,
  MatrixTimelineItem item, {
  required bool canForwardToConest,
}) {
  final user = client.userId;
  if (!client.signedIn || user == null || user.isEmpty) return const {};
  final room = client.room(roomId);
  if (room == null ||
      room.invited ||
      item.eventId.isEmpty ||
      item.kind == MatrixItemKind.membership ||
      item.kind == MatrixItemKind.redacted ||
      !identical(client.loadedTimeline(roomId)?[item.eventId], item)) {
    return const {};
  }

  final mine = item.sender == user;
  final readable = item.kind != MatrixItemKind.undecryptable;
  final hasText = readable && item.body.isNotEmpty;
  final hasMedia = item.media != null;
  final file = switch (item.kind) {
    MatrixItemKind.audio || MatrixItemKind.video || MatrixItemKind.file => true,
    _ => false,
  };
  return Set.unmodifiable({
    if (readable) MessageAction.reply,
    if (readable) MessageAction.react,
    if (hasText) MessageAction.copyText,
    if (hasText && canForwardToConest) MessageAction.forwardTextToConest,
    if (mine &&
        (item.kind == MatrixItemKind.text ||
            client.canEditCaption(roomId, item)))
      MessageAction.edit,
    if (mine) MessageAction.deleteForEveryone,
    if (hasMedia && item.kind == MatrixItemKind.image)
      MessageAction.previewImage,
    if (hasMedia && file) MessageAction.downloadFile,
  });
}

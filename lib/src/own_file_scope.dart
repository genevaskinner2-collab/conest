part of 'messenger_controller.dart';

/// Metadata follows its chat. A file or media choice limits automatic
/// transfers separately. A user's explicit download still requires an
/// eligible chat, an authorized device and the normal resource checks.
extension _OwnFileScope on MessengerController {
  bool _automaticOwnFile(
    String chat,
    AttachmentDescriptor file, {
    bool history = false,
    DateTime? messageTime,
  }) {
    final me = identity;
    if (me == null || !_ownSyncAllowsChat(chat)) return false;
    final prefs = _effectiveHistoryLimits(me);
    if (prefs.legacyDefaults) return !history;
    final kind = AutomaticDownloads.categoryFor(
      mimeType: file.mimeType,
      voice: file.voiceMetadata != null,
      asFile: file.presentation == AttachmentPresentation.file,
    );
    final category = kind == DownloadCategory.file
        ? SyncCategory.files
        : SyncCategory.media;
    switch (prefs.amount(category)) {
      case SyncAmount.off:
        return false;
      case SyncAmount.all:
        return true;
      case SyncAmount.recent:
        final cutoff = _now().subtract(Duration(days: prefs.windowDays));
        return file.createdAt.isAfter(cutoff) &&
            (messageTime == null || messageTime.isAfter(cutoff));
    }
  }

  bool _ownFileCurrent(String chat, String id, AttachmentDescriptor file) {
    final message = _messageById(chat, id);
    return message != null &&
        !message.deleted &&
        identical(message.attachment, file) &&
        _automaticOwnFile(chat, file, messageTime: message.createdAt);
  }

  bool _ownTransferAllowed(_InboundAttachmentState state) =>
      _fileSyncPermission.allowed &&
      _ownSyncAllowsChat(state.chatId) &&
      (!state.automaticAdmission ||
          _automaticOwnFile(state.chatId, state.descriptor));

  bool _ownFileAdvertisementAllowed(String id) {
    if (!_locallyAvailableAttachments.contains(id)) return false;
    final message = messageForAttachment(id);
    final file = message?.attachment;
    if (message == null || file == null || message.deleted) return false;
    final chat = message.outbound
        ? message.recipientDeviceId
        : message.senderDeviceId;
    return _automaticOwnFile(chat, file, messageTime: message.createdAt);
  }

  bool _ownFileRequestCurrent(
    ContactRecord peer,
    _InboundAttachmentState state,
  ) {
    if (!peer.ownDevice) return !state.fromOwnDevice;
    final current = _contactByDeviceId(peer.deviceId);
    return _ownTransferAllowed(state) &&
        current != null &&
        current.ownDevice &&
        current.canSendOutbound &&
        current.accountId == peer.accountId &&
        MessengerController._sameKeys(current, peer) &&
        !isOwnDeviceUnconfirmed(current) &&
        accountDevices?.deviceFor(peer.deviceId) != null;
  }
}

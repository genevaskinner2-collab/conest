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
    return _ownFileAllowed(
      chat,
      file,
      history: history,
      messageTime: messageTime,
    );
  }

  bool _ownFileAllowed(
    String chat,
    AttachmentDescriptor file, {
    bool history = false,
    bool manual = false,
    DateTime? messageTime,
  }) {
    final snapshot = _snapshot;
    final me = identity;
    if (me == null) return false;
    final prefs = _effectiveHistoryLimits(me);
    final media =
        !manual &&
        !prefs.legacyDefaults &&
        AutomaticDownloads.categoryFor(
              mimeType: file.mimeType,
              voice: file.voiceMetadata != null,
              asFile: file.presentation == AttachmentPresentation.file,
            ) !=
            DownloadCategory.file;
    final allowed = prefs.allowsFile(
      saved: chat == 'saved' || chat == me.deviceId,
      media: media,
      history: history,
      manual: manual,
      descriptor: file.createdAt,
      message: messageTime,
      clock: _now,
    );
    return allowed &&
        identical(snapshot, _snapshot) &&
        identical(prefs, _effectiveHistoryLimits(me));
  }

  bool _ownFileCurrent(String chat, String id, AttachmentDescriptor file) {
    final message = _messageById(chat, id);
    return message != null &&
        !message.deleted &&
        identical(message.attachment, file) &&
        _automaticOwnFile(chat, file, messageTime: message.createdAt);
  }

  bool _ownTransferAllowed(_InboundAttachmentState state) {
    if (!conestActive ||
        _historyInactive ||
        !_fileSyncPermission.allowed ||
        !identical(_inboundAttachments[state.descriptor.id], state)) {
      return false;
    }
    final snapshot = _snapshot;
    final original = _messageById(state.chatId, state.messageId);
    final file = original?.attachment;
    // A resumed descriptor and its message may have been decoded separately.
    // Keep a manual download bound to its live row just like an automatic one.
    if (original == null ||
        original.deleted ||
        file == null ||
        file.id != state.descriptor.id ||
        file.fileHashBase64 != state.descriptor.fileHashBase64 ||
        file.sizeBytes != state.descriptor.sizeBytes ||
        !file.createdAt.isAtSameMomentAs(state.descriptor.createdAt) ||
        file.mimeType != state.descriptor.mimeType ||
        file.presentation != state.descriptor.presentation ||
        (file.voiceMetadata == null) !=
            (state.descriptor.voiceMetadata == null)) {
      return false;
    }
    return _ownFileAllowed(
          state.chatId,
          state.descriptor,
          manual: !state.automaticAdmission,
          messageTime: original.createdAt,
        ) &&
        conestActive &&
        identical(snapshot, _snapshot);
  }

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
    if (!_ownTransferAllowed(state)) return false;
    final owner = _historyOwner(peer.deviceId, account: peer.accountId);
    return conestActive &&
        owner != null &&
        owner.encryption == peer.publicKeyBase64 &&
        owner.signing == peer.signingPublicKeyBase64;
  }
}

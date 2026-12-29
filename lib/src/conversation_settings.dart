part of 'messenger_controller.dart';

extension _ConversationSettings on MessengerController {
  /// One local write path for settings and drafts. A draft can change
  /// while a read mark is in flight, so never restore a captured history.
  Future<void> _updateConversation(
    ConversationKind kind,
    String id, {
    bool? pinned,
    bool? archived,
    bool? muted,
    Duration? mutedFor,
    bool? mentionsOnly,
    String? draft,
  }) async {
    final owner = _directInboxOwner;
    bool active() =>
        !_disposed && identity != null && identical(owner, _directInboxOwner);
    if (!active()) return;
    final now = draft == null ? _now() : null;
    if (!active()) return;
    final source = _snapshot.conversations;
    final current = _draftConversation(kind, id);
    if (!active() ||
        !identical(source, _snapshot.conversations) ||
        (kind == ConversationKind.group && _groupChatHidden(id))) {
      return;
    }
    final index = source.indexWhere(
      (entry) => entry.kind == kind && entry.id == current.id,
    );
    final ConversationRecord updated;
    bool dismiss = false;
    if (draft != null) {
      if (current.draft == draft) return;
      updated = current.copyWith(draft: draft);
    } else {
      final result = ConversationSettings.update(
        now: now!,
        previous: current.mutedUntil,
        wasPinned: current.pinned,
        wasArchived: current.archived,
        wasPermanent: current.muted,
        wasMentionsOnly: current.mentionsOnly,
        pinned: pinned,
        archived: archived,
        muted: muted,
        mutedFor: mutedFor,
        mentionsOnly: mentionsOnly,
      );
      dismiss = result.dismiss;
      if (index >= 0 && !result.changed && !dismiss) return;
      updated = current.copyWith(
        pinned: result.pinned,
        archived: result.archived,
        muted: result.permanent,
        mutedUntil: result.until,
        clearMutedUntil: result.until == null,
        mentionsOnly: result.mentionsOnly,
      );
    }
    final conversations = List<ConversationRecord>.of(source);
    if (index < 0) {
      conversations.add(updated);
    } else {
      conversations[index] = updated;
    }
    _snapshot = _snapshot.copyWith(conversations: conversations);
    if (draft != null) {
      _draftChanges.add((kind, id, draft));
      if (active()) await _saveSnapshotSilently(notify: false, debounce: true);
      return;
    }
    await _saveSnapshotSilently();
    if (!active() || !dismiss) return;
    final at = _now();
    if (!active()) return;
    final live = _snapshot.conversations
        .where((entry) => entry.kind == kind && entry.id == current.id)
        .firstOrNull;
    if (live != null && live.mutedAt(at)) {
      await _platformBridge.dismissMessageNotification(
        conversationId: current.id,
      );
    }
  }

  List<String> _folderMembers(String? folderId) {
    if (folderId == null || folderId == 'all') return const [];
    return _snapshot.chatFolders
            .where((folder) => folder.id == folderId)
            .firstOrNull
            ?.conversationIds ??
        const [];
  }

  Future<ChatFolder> _writeFolder(
    String? folderId,
    String? name,
    Iterable<String>? members,
  ) async {
    final owner = appModeOwner;
    final source = _snapshot.chatFolders;
    final index = folderId == null
        ? -1
        : source.indexWhere((folder) => folder.id == folderId);
    final trimmed = name?.trim();
    final action = folderAction(
      folderId == null ? FolderEvent.create : FolderEvent.update,
      source.length,
      index: index,
      name: trimmed,
    );
    if (action == FolderAction.missing) throw StateError('Folder not found.');
    if (action == FolderAction.invalidName) {
      throw ArgumentError('Folder names must contain 1–48 characters.');
    }
    final now = _now();
    final folder = action == FolderAction.create
        ? ChatFolder(
            id: _randomId('folder'),
            name: trimmed!,
            conversationIds: members ?? const [],
            createdAt: now,
            updatedAt: now,
          )
        : source[index].copyWith(
            name: trimmed,
            conversationIds: members,
            updatedAt: now,
          );
    // Membership can be provided by a lazy iterable. Do not publish over
    // a concurrent profile or folder change while materializing it.
    if (owner == null ||
        !identical(owner, appModeOwner) ||
        !identical(source, _snapshot.chatFolders)) {
      throw StateError('The folder list changed. Review it again.');
    }
    final folders = [...source];
    if (action == FolderAction.create) {
      folders.add(folder);
    } else {
      folders[index] = folder;
    }
    _snapshot = _snapshot.copyWith(chatFolders: folders);
    await _saveSnapshotSilently();
    return folder;
  }

  Future<void> _arrangeFolders({
    String? remove,
    int from = -1,
    int to = -1,
  }) async {
    final owner = appModeOwner;
    if (owner == null) return;
    final source = _snapshot.chatFolders;
    final index = remove == null
        ? from
        : source.indexWhere((folder) => folder.id == remove);
    final action = folderAction(
      remove == null ? FolderEvent.reorder : FolderEvent.delete,
      source.length,
      index: index,
      destination: to,
    );
    if (action == FolderAction.skip) return;
    final folders = [...source];
    if (action == FolderAction.delete) {
      folders.removeWhere((folder) => folder.id == remove);
    } else {
      final folder = folders.removeAt(from);
      folders.insert(to, folder.copyWith(updatedAt: _now()));
    }
    if (!identical(owner, appModeOwner) ||
        !identical(source, _snapshot.chatFolders)) {
      return;
    }
    _snapshot = _snapshot.copyWith(chatFolders: folders);
    await _saveSnapshotSilently();
  }
}

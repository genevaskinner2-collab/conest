import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../feature_models.dart' show VoiceRecordingResult;
import '../storage_capacity.dart';
import 'td_engine.dart';
import 'telegram_api_keys.dart';
import 'telegram_deletions.dart';
import 'telegram_delivery.dart';
import 'telegram_dialogs.dart';
import 'telegram_document.dart';
import 'telegram_draft_resume.dart';
import 'telegram_eviction.dart';
import 'telegram_file_index.dart';
import 'telegram_invites.dart';
import 'telegram_members.dart';
import 'telegram_message_update.dart';
import 'telegram_models.dart';
import 'telegram_mods.dart';
import 'telegram_photo_album.dart';
import 'telegram_policy.dart';
import 'telegram_positions.dart';
import 'telegram_poll.dart';
import 'telegram_reactions.dart';
import 'telegram_recovery.dart';
import 'telegram_retry_policy.dart';
import 'telegram_search.dart';
import 'telegram_spoilers.dart';
import 'telegram_unread.dart';
import 'telegram_video.dart';
import 'telegram_voice.dart';

part 'telegram_ballot.dart';
part 'telegram_comment_reply.dart';
part 'telegram_context.dart';
part 'telegram_creation.dart';
part 'telegram_directory.dart';
part 'telegram_discussion.dart';
part 'telegram_history_media.dart';
part 'telegram_invitation.dart';
part 'telegram_album_creation.dart';
part 'telegram_poll_creation.dart';
part 'telegram_post_review.dart';
part 'telegram_spoiler_creation.dart';
part 'telegram_retry.dart';
part 'telegram_transfers.dart';

/// Where sign-in stands, following TDLib's authorization states.
enum TgAuth {
  /// Not started, or TDLib is starting.
  starting,
  waitPhone,
  waitEmail,
  waitEmailCode,
  waitCode,
  waitPassword,

  /// The number has no Telegram account. Conest only logs in; it does not
  /// sign people up.
  noAccount,

  /// A QR code is shown for another Telegram app to scan.
  waitQr,
  ready,
  loggedOut,
  closed,
}

enum TelegramConnection { unknown, offline, connecting, syncing, online }

enum _ListResult { loaded, complete, failed, transient }

enum _MessageChange {
  edit('can_be_edited'),
  deleteForMe('can_be_deleted_only_for_self'),
  deleteForAll('can_be_deleted_for_all_users'),
  discard('can_be_deleted_only_for_self'),
  pin('can_be_pinned'),
  unpin('is_pinned');

  const _MessageChange(this.field);
  final String field;
}

typedef _FileLocation = ({int chat, int index, int message});

/// File progress does not change message identity or the paging cursor.
/// Keep only progress observed during this exact read. Content edits, deletes
/// and login changes still retire the read through _historyTurns.
final class _TelegramHistoryPage {
  final files = <int, TgFile>{};
  bool record(TgFile file) {
    if (identical(files[file.id], file)) return true;
    if (files.length >= maxTelegramMessagesPerChat &&
        !files.containsKey(file.id)) {
      return false;
    }
    files[file.id] = file;
    return true;
  }
}

// Paging a healthy list and retrying an initial load share one turn. Either
// consumes both controls without forgetting which lists still need a retry.
final class _ListTurn {
  _ListTurn(this.missing);
  final List<String> missing;
}

/// Ephemeral identity of one successful getMe. A same-account reconnect
/// can retain pending relay copies without reviving controls from the old UI.
final class TelegramBridgeLogin {
  TelegramBridgeLogin._(this._actor, TelegramBridgeLogin? previous)
    : _batch = previous != null && previous._actor == _actor
          ? previous._batch
          : Object();

  final int _actor;
  final Object _batch;

  bool sharesPendingBatch(TelegramBridgeLogin? other) =>
      identical(_batch, other?._batch);
}

/// No draft text or plugin output belongs in the user-facing error.
final class TelegramFilterBlocked extends StateError {
  TelegramFilterBlocked() : super('Telegram draft blocked.');
}

/// One version of a local composer. Its identity distinguishes a later edit
/// even if the user types the original text again while a send is pending.
final class TelegramDraft {
  TelegramDraft._(this.text, TgMessage? reply)
    : _reply = reply == null
          ? null
          : (
              id: reply.id,
              sender: reply.senderId,
              outgoing: reply.outgoing,
              edited: reply.editedAt,
              revision: WeakReference(reply.content.revision),
            );

  final String text;
  // Do not retain deleted messages or their files to remember a reply.
  final ({
    int id,
    int sender,
    bool outgoing,
    DateTime? edited,
    WeakReference<Object> revision,
  })?
  _reply;
  int? _pendingId;
  int? _failedId;
  bool _submitting = false;
  // A timeout or malformed acknowledgement can still mean the message
  // was sent. Never offer this same revision as an unsent draft on resume.
  bool _attempted = false;
  bool get submitting => _submitting;
  Map<int, bool>? _earlyResults;
}

/// A single in-process handoff for a temporary service pause. No files,
/// reply targets, message identifiers or submission state are carried.
final class TelegramPausedDrafts {
  TelegramPausedDrafts._(this._login, this._directory, this._owns, this._rows);
  final TelegramBridgeLogin _login;
  final String _directory;
  final bool Function(TelegramClient) _owns;
  final Map<int, (TelegramDraftScope, String)> _rows;
  bool _claimed = false;

  bool _current(TelegramClient client) {
    try {
      return _owns(client);
    } catch (_) {
      // An unavailable vault cannot prove the selected session.
      return false;
    }
  }

  bool _claim(TelegramBridgeLogin? previous, TelegramClient client) {
    if (_claimed) return false;
    _claimed = true;
    return identical(_login, previous) &&
        _directory == client.databaseDirectory &&
        client.bridgeLogin?.sharesPendingBatch(previous) == true &&
        _current(client);
  }
}

/// A Telegram client over TDLib, the way other third-party clients are
/// built: chats, history, sending, files, reactions, folders. It signs in
/// with a phone number (code, then the 2FA password) or a QR code, never
/// signs up, and shows the sponsored messages Telegram requires in
/// channels. The login session lives in TDLib's own database on this
/// device, encrypted with a key kept in the vault, and is never copied to
/// other devices.
class TelegramClient extends ChangeNotifier {
  TelegramClient({
    required this.engine,
    required this.keys,
    required this.databaseDirectory,
    required this.filesDirectory,
    required this.databaseKey,
    TelegramMods? mods,
    this.languageCode = 'en',
    this.log,
    bool Function()? canAuthenticate,
    bool Function()? canAutoRecover,
    TelegramBridgeLogin? pausedBridgeLogin,
    TelegramPausedDrafts? pausedDrafts,
  }) : _resumingLogin = pausedBridgeLogin,
       _pausedDrafts = pausedDrafts,
       _canAuthenticate = canAuthenticate,
       _canAutoRecover = canAutoRecover,
       mods = mods ?? TelegramMods();

  final TdEngine engine;
  late final _uploads = TelegramGeneratedUploads(engine);
  final TelegramApiKeys keys;
  final String databaseDirectory;
  final String filesDirectory;

  /// Base64 of the 32 random bytes that encrypt TDLib's database.
  final String databaseKey;
  final TelegramMods mods;
  final String languageCode;
  final void Function(String line)? log;

  /// Called for each new message that arrives or is sent while the client
  /// runs (not for history loaded on request): the bridge to other devices.
  void Function(TgMessage message, TgChat chat)? onLiveMessage;

  /// A pending convenience copy must not outlive an edit or deletion of
  /// its original. No Telegram content is needed to withdraw it.
  void Function(int chatId, int messageId)? onWithdrawMessage;
  void Function(int chatId)? onWithdrawChat;

  /// Only TDLib decides which incoming messages should notify. History,
  /// restored active notifications and ordinary message updates stay quiet.
  void Function(Map<String, dynamic> update)? onNotification;
  void Function(int? chatId)? onNotificationState;

  TgAuth auth = TgAuth.starting;
  TelegramConnection _connection = TelegramConnection.unknown;
  TelegramConnection get connection => _connection;
  final bool Function()? _canAutoRecover;
  bool get canAutoRecover =>
      _startupCurrent(_startupGeneration) && (_canAutoRecover?.call() ?? true);
  TelegramRecovery _recovery = TelegramRecovery();

  /// The tg://login link for the QR code while [auth] is waitQr.
  String? qrLink;

  /// Identifies the current prompt even when TDLib replaces one code with
  /// another. QR refreshes must not interrupt manual phone entry.
  int? get challengeRevision => switch (auth) {
    TgAuth.waitPhone ||
    TgAuth.waitEmail ||
    TgAuth.waitEmailCode ||
    TgAuth.waitCode ||
    TgAuth.waitPassword => _startupGeneration,
    _ => null,
  };

  /// Only fixed provider error names are safe to retain or render.
  String? authError;
  final bool Function()? _canAuthenticate;
  int? _authInFlight;
  Timer? _codeWait;
  bool _codeRequestReady = false;
  bool get canRequestAnotherCode =>
      _codeRequestReady &&
      !_closed &&
      !_loggingOut &&
      (auth == TgAuth.waitCode || auth == TgAuth.waitEmailCode);
  // These prompts allow a different phone or QR sign-in before the user
  // completes the current login. This never changes a signed-in account.
  bool get canCorrectLoginNumber =>
      !_closed &&
      !_loggingOut &&
      switch (auth) {
        TgAuth.waitEmail ||
        TgAuth.waitEmailCode ||
        TgAuth.waitCode ||
        TgAuth.waitPassword => true,
        _ => false,
      };
  TelegramBridgeLogin? _resumingLogin;
  TelegramBridgeLogin? _login;
  bool _loggingOut = false;
  bool _retired = false;
  Future<void>? _signingOut;

  TelegramBridgeLogin? get bridgeLogin =>
      !_closed &&
          !_loggingOut &&
          auth == TgAuth.ready &&
          _login?._actor == selfUserId
      ? _login
      : null;

  int _selfUserId = 0;
  int get selfUserId => _selfUserId;
  set selfUserId(int value) {
    if (value != _selfUserId) {
      _drafts.clear();
      if (_pausedDrafts?._claimed == true) _pausedDrafts = null;
    }
    _selfUserId = value;
  }

  // TDLib may re-enter ready without reporting closed first. While getMe
  // is outstanding, an earlier login cannot supply visible chat data.
  int _cachedActor = 0;
  String selfName = '';
  ({int actor, String name, Object revision})? _ownName;

  /// Opaque proof of the cached own name, scoped to this login. Compare
  /// by identity at use, never persist. No profile lookup is performed.
  Object? get ownNameRevision {
    final current = _ownName;
    if (_closed ||
        auth != TgAuth.ready ||
        current == null ||
        current.actor != selfUserId ||
        current.name != selfName ||
        current.name.trim().isEmpty) {
      return null;
    }
    return current.revision;
  }

  final _dialogs = TgDialogStore();
  Map<int, TgChat> get chats => _dialogs;
  final _privateByUser = <int, TgChat>{};
  final _supergroups = <int, TgChat>{};
  final _basicGroups = <int, TgChat>{};
  final _roleRequests = Expando<Object>();

  static const maxDrafts = 64;
  final _drafts = <int, TelegramDraft>{};
  TelegramPausedDrafts? _pausedDrafts;

  /// Call immediately before retiring this client. Only the matching
  /// local service can claim the result after authenticating the new one.
  TelegramPausedDrafts? pauseDrafts(bool Function(TelegramClient) owns) {
    final login = bridgeLogin;
    if (login == null || _drafts.isEmpty) return null;
    final rows = <int, (TelegramDraftScope, String)>{};
    for (final entry in _drafts.entries) {
      final chat = chats[entry.key];
      if (chat == null || chat.id != entry.key) continue;
      final scope = TelegramDraftResume.scope(login._actor, chat);
      final draft = entry.value;
      if (TelegramDraftResume.accept(
        scope,
        scope,
        draft.text.length,
        sameSession: identical(login, bridgeLogin),
        writable: chat.canPost,
        reply: draft._reply != null,
        attempted:
            draft._attempted ||
            draft._submitting ||
            draft._pendingId != null ||
            draft._failedId != null,
      )) {
        rows[entry.key] = (scope, draft.text);
      }
    }
    return rows.isEmpty
        ? null
        : TelegramPausedDrafts._(login, databaseDirectory, owns, rows);
  }

  void _resumeDraft(TgChat chat, {bool roleKnown = false}) {
    final paused = _pausedDrafts;
    if (paused == null || bridgeLogin == null || !paused._claimed) return;
    final saved = paused._rows[chat.id];
    if (saved == null) return;
    final scope = TelegramDraftResume.scope(selfUserId, chat);
    // A channel starts read-only. Only wait until the first role result.
    if (!roleKnown &&
        chat.kind == TgChatKind.channel &&
        !chat.canPost &&
        saved.$1 == scope) {
      return;
    }
    paused._rows.remove(chat.id);
    if (paused._rows.isEmpty) _pausedDrafts = null;
    if (_drafts.length >= maxDrafts || _drafts.containsKey(chat.id)) return;
    if (!TelegramDraftResume.accept(
      saved.$1,
      scope,
      saved.$2.length,
      sameSession:
          bridgeLogin?.sharesPendingBatch(paused._login) == true &&
          paused._current(this),
      writable: chat.canPost,
      reply: false,
      attempted: false,
    )) {
      return;
    }
    _draftRevision++;
    _drafts[chat.id] = TelegramDraft._(saved.$2, null);
    _draftChanges.add(chat.id);
  }

  int _draftRevision = 0;

  /// Account changes end this login. Confirm only the edits present when
  /// asking, including drafts waiting for a send acknowledgement.
  int? get draftRevision =>
      bridgeLogin == null || _drafts.isEmpty ? null : _draftRevision;

  final _changing = <(TelegramBridgeLogin, int, int)>{};
  final _answering = <(TelegramBridgeLogin, int)>{};
  // A newer authority update supersedes even a successful lookup in flight.
  final _reviewedPosts = <(TelegramBridgeLogin, int), bool>{};
  void _invalidatePost(int? chatId) {
    if (_reviewedPosts.isEmpty || chatId == null) return;
    final login = bridgeLogin;
    if (login == null) return;
    final key = (login, chatId);
    if (_reviewedPosts.containsKey(key)) {
      _reviewedPosts[key] = true;
      _uploads.checkCurrent();
    }
  }

  final _draftChanges = StreamController<int>.broadcast(sync: true);

  /// Notify only open composers. Typing does not refresh the chat list,
  /// write to the vault or publish drafts to TDLib.
  Stream<int> get draftChanges => _draftChanges.stream;

  TelegramDraft? draftOf(int chatId) {
    if (bridgeLogin == null || !chats.containsKey(chatId)) return null;
    final draft = _drafts[chatId];
    return draft?._pendingId == null ? draft : null;
  }

  TgMessage? draftReply(int chatId) {
    final reply = draftOf(chatId)?._reply;
    if (reply == null) return null;
    final row = visibleMessage(chatId, reply.id);
    if (row == null ||
        row.senderId != reply.sender ||
        row.outgoing != reply.outgoing ||
        row.editedAt != reply.edited ||
        !identical(row.content.revision, reply.revision.target) ||
        row.content.kind == TgContentKind.deleted) {
      return null;
    }
    return row;
  }

  TelegramDraft? saveDraft(
    TelegramBridgeLogin login,
    int chatId,
    String text, {
    TgMessage? reply,
  }) {
    if (!identical(login, bridgeLogin) || chats[chatId]?.canPost != true) {
      return null;
    }
    if (reply != null && (reply.chatId != chatId || !hasCurrentTarget(reply))) {
      reply = null;
    }
    _draftRevision++;
    _pausedDrafts?._rows.remove(chatId);
    _drafts.remove(chatId);
    // Keep an oversized paste in its live field only. Never restore a
    // truncated message or an older version that the user replaced.
    if (text.length <= maxTelegramTextChars &&
        (text.isNotEmpty || reply != null)) {
      if (_drafts.length >= maxDrafts) _drafts.remove(_drafts.keys.first);
      _drafts[chatId] = TelegramDraft._(text, reply);
    }
    _draftChanges.add(chatId);
    return _drafts[chatId];
  }

  final Map<int, List<TgMessage>> _messages = {};
  // TDLib can send messages before the chat or after its eviction. Reserve
  // one ordinary window in total, split into opening pages for unseen chats.
  static const _orphanLimit = 8;
  static const _orphanPage = maxTelegramMessagesPerChat ~/ _orphanLimit;
  final _orphanChats = <int>{};
  // Cache complete sets of (chat, message) pairs, including empty sets.
  // Indexes are hints since inserts and trims can shift existing rows.
  static const _trackedFiles = 8;
  static const _locationsPerFile = 256;
  final _fileLocations = <int, List<_FileLocation>>{};
  final _fileIndex = TelegramFileIndex();
  int _fileRowsScanned = 0;
  @visibleForTesting
  int get fileRowsScannedForTesting => _fileRowsScanned;
  @visibleForTesting
  bool get allocatedFileIndexForTesting => _fileIndex.allocated;
  final Map<int, String> userNames = {};

  /// Users that are bots (their chats get no plugin command expansion).
  final Set<int> botUsers = {};
  List<TgFolder> folders = const [];
  final _transfers = _TelegramTransfers();
  Map<int, TgFile> get files => _transfers;
  StreamSubscription<Map<String, dynamic>>? _subscription;
  bool _closed = false;
  Future<void>? _closing;
  int _startupGeneration = 0;
  void Function({bool automatic})? _retryChats;
  _ListTurn? _nextListPage;
  final _completeLists = <String>{};
  final _failedLists = <String>{};

  /// Single-use recovery for this login. Cached chats remain available.
  VoidCallback? get retryChats =>
      _nextListPage != null && chats.length >= maxTelegramChats
      ? null
      : _retryChats;
  final Set<int> _fullyLoaded = {};
  final _historyTurns = <int, _TelegramHistoryPage>{};
  // A chat-list snapshot may be older than the next history reply. A
  // live preview update, however, can announce an as yet unloaded row.
  final _pendingPreview = <int, int>{};
  // Keep displayable rows from malformed replies without granting a read
  // on this window, even if a different screen reopens it.
  final _partialHistory = Expando<bool>();

  bool _needsLatest(int id) {
    final window = _messages[id];
    return window != null && _partialHistory[window] == true;
  }

  final _unreadAnchors =
      <int, ({TgChat chat, int actor, int marker, int id})>{};

  /// Only ordered history fetched from the latest row through the exact inbox
  /// marker can prove an anchor. Sparse cached IDs cannot.
  int? firstUnreadAnchor(int chatId) {
    final anchor = _unreadAnchors[chatId];
    if (anchor == null) return null;
    final chat = chats[chatId];
    if (identical(anchor.chat, chat) &&
        bridgeLogin != null &&
        selfUserId == anchor.actor &&
        chat!.unread > 0 &&
        chat.currentInboxMarker == anchor.marker) {
      final message = visibleMessage(chatId, anchor.id);
      if (message != null &&
          !message.outgoing &&
          message.content.kind != TgContentKind.deleted) {
        return anchor.id;
      }
    }
    _unreadAnchors.remove(chatId);
    return null;
  }

  void _noteHistoryChange(int chatId) {
    _historyTurns.remove(chatId);
    _unreadAnchors.remove(chatId);
  }

  /// A preview can exist without a loaded history. Apply the same filters
  /// at display time, while the exact chat and message are still current.
  bool showsPreview(
    TelegramBridgeLogin? login,
    TgChat chat,
    TgMessage? message,
  ) =>
      login != null &&
      identical(login, bridgeLogin) &&
      identical(chats[chat.id], chat) &&
      identical(chat.lastMessage, message) &&
      (message == null ||
          (message.chatId == chat.id &&
              ((mods.hiddenWords.isEmpty && mods.plugins.isEmpty) ||
                  !mods.hidden(message))));

  /// Messages of [chatId], oldest first, without those mods hide.
  List<TgMessage> messagesOf(int chatId) {
    if (bridgeLogin == null) return const [];
    return [
      for (final message in _messages[chatId] ?? const <TgMessage>[])
        if (!mods.hidden(message)) message,
    ];
  }

  /// Locate an exact message in an oldest-first snapshot, including one
  /// filtered by [messagesOf]. A removed anchor has no nearby substitute.
  static int historyIndexOf(List<TgMessage> rows, int id) {
    final at = _position(rows, id);
    return at < rows.length && rows[at].id == id ? at : -1;
  }

  /// Never treat a live message as a scheduled cancellation target. Check
  /// the raw history so a local filter cannot hide an ID collision.
  bool separateFromHistory(TgChat chat, int id) =>
      bridgeLogin != null &&
      identical(chat, chats[chat.id]) &&
      chat.lastMessage?.id != id &&
      historyIndexOf(_messages[chat.id] ?? const <TgMessage>[], id) < 0;

  /// Whether [chatId]'s whole history is loaded.
  bool historyComplete(int chatId) => _fullyLoaded.contains(chatId);

  /// Older rows would be immediately evicted, even when filters hide rows.
  bool historyWindowFull(int chatId) =>
      (_messages[chatId]?.length ?? 0) >= maxTelegramMessagesPerChat;

  /// Tie a page action to the original raw cursor, even when filters hide
  /// the first row. Keep only the cursor, never a copy of the message list.
  bool Function() retainOlderPage(TgChat chat) {
    final login = bridgeLogin;
    final first = _messages[chat.id]?.firstOrNull?.id;
    return () =>
        login != null &&
        identical(login, bridgeLogin) &&
        identical(chat, chats[chat.id]) &&
        !historyComplete(chat.id) &&
        !historyWindowFull(chat.id) &&
        first == _messages[chat.id]?.firstOrNull?.id;
  }

  TelegramDirectory? _memberDirectory;

  TelegramDirectory? memberDirectory(TgChat chat) {
    if (bridgeLogin == null ||
        !identical(chats[chat.id], chat) ||
        (chat.kind != TgChatKind.group &&
            !(chat.kind == TgChatKind.channel && chat.channelAdministrator))) {
      return null;
    }
    _memberDirectory?.close();
    return _memberDirectory = TelegramDirectory._members(this, chat);
  }

  TelegramEarlierHistory? _earlier;
  // Closing a route cannot cancel an already-issued TDLib request.
  bool _earlierPending = false;

  bool canBrowseEarlier(TgChat chat) =>
      bridgeLogin != null &&
      chat.id != 0 &&
      identical(chats[chat.id], chat) &&
      historyWindowFull(chat.id) &&
      !historyComplete(chat.id) &&
      _messages[chat.id]!.first.id > 0 &&
      chat.supportsHistoryPages;

  TelegramEarlierHistory? comments(TgChat chat, TgMessage post) {
    if (_earlier != null || !identical(chats[chat.id], chat)) return null;
    final discussion = _TelegramDiscussion(post);
    if (!discussion.valid(this, chat)) return null;
    final page = _earlier = TelegramEarlierHistory._(
      this,
      chat,
      0,
      discussion: discussion,
    );
    // Live window eviction can remove the source without a delete update.
    addListener(page._checkSource);
    return page;
  }

  TelegramEarlierHistory? earlierHistory(TgChat chat) {
    if (_earlier != null || !canBrowseEarlier(chat)) return null;
    final boundary = _messages[chat.id]!.first.id;
    return _earlier = TelegramEarlierHistory._(this, chat, boundary);
  }

  /// An explicit request for a TDLib filter, independent of both local
  /// text search and the live window. No typed query is sent to Telegram.
  TelegramEarlierHistory? filteredHistory(
    TgChat chat,
    TelegramHistoryFilter filter,
  ) {
    if (_earlier != null ||
        bridgeLogin == null ||
        chat.id == 0 ||
        !identical(chats[chat.id], chat) ||
        chat.kind == TgChatKind.secret ||
        chat.kind == TgChatKind.other) {
      return null;
    }
    return _earlier = TelegramEarlierHistory._(this, chat, 0, filter: filter);
  }

  bool canSearchHistory(TgChat chat) =>
      bridgeLogin != null &&
      chat.id != 0 &&
      identical(chats[chat.id], chat) &&
      chat.kind != TgChatKind.secret &&
      chat.kind != TgChatKind.other &&
      (_messages[chat.id]?.isNotEmpty ?? false);

  /// Searching starts with a snapshot of the loaded rows. Older pages are
  /// fetched only on request, with the same exclusive cursor as browsing.
  /// Typed queries never leave the device, including in member channels.
  TelegramEarlierHistory? searchHistory(TgChat chat) {
    if (_earlier != null || !canSearchHistory(chat)) return null;
    final loaded = _messages[chat.id]!;
    final result = TelegramEarlierHistory._(
      this,
      chat,
      loaded.first.id,
      searching: true,
    ).._showLoaded(loaded);
    return _earlier = result;
  }

  /// The chats of a list (`main`, `archive`, `folder:<id>`), newest first.
  List<TgChat> chatList([String list = 'main']) => bridgeLogin == null
      ? const []
      : _dialogs.ordered(list, TelegramDialogs.order);

  bool get hasArchivedChats => bridgeLogin != null && _dialogs.hasArchive;

  String nameOf(int userId) => userNames[userId] ?? '';

  // A contact sync can deliver thousands of unrelated names. Group rows
  // subscribe only while mounted and share one signal per displayed sender.
  final _namesInView = <int, _SenderName>{};

  ValueListenable<String> senderName(int id) {
    final login = bridgeLogin;
    if (login == null || id <= 0) return const _NoSenderName();
    return _namesInView.putIfAbsent(id, () => _SenderName(this, login, id));
  }

  /// Starts TDLib. Sign-in then proceeds through [auth].
  Future<void> start() async {
    if (_closed || _subscription != null) return;
    _subscription = engine.updates.listen(
      (update) {
        try {
          _onUpdate(update);
        } catch (error) {
          log?.call('Telegram: update failed (${error.runtimeType}).');
        }
      },
      onError: _engineUnavailable,
      onDone: () => _engineUnavailable(const TdError(0, 'reader stopped')),
    );
    // The first request makes TDLib report its authorization state.
    unawaited(_startupRequest({'@type': 'getOption', 'name': 'version'}));
  }

  // A failed reader or database setup cannot continue sign-in. Retire this
  // client and use the panel's manual retry. TelegramService waits for the
  // close confirmation before it can reopen the same encrypted database.
  void _engineUnavailable(Object error) {
    if (_closed || _loggingOut) return;
    log?.call('Telegram: engine unavailable (${error.runtimeType}).');
    unawaited(
      close().catchError((Object error) {
        log?.call('Telegram: close failed (${error.runtimeType}).');
      }),
    );
    notifyListeners();
  }

  Future<void> close() =>
      _closing ??= _close().catchError((Object error, StackTrace trace) {
        _closing = null;
        Error.throwWithStackTrace(error, trace);
      });

  Future<void> _close() async {
    _closed = true;
    onNotificationState?.call(null);
    _login = null;
    _resumingLogin = null;
    _retryChats = null;
    _ownName = null;
    qrLink = null;
    authError = null;
    auth = TgAuth.closed;
    _earlier?.close();
    _clear();
    try {
      await _subscription?.cancel();
    } finally {
      await engine.close();
    }
  }

  /// Tells listeners something outside the client changed (mod settings).
  void refresh() {
    if (bridgeLogin == null) {
      _drafts.clear();
    } else {
      _drafts.removeWhere((id, _) => !chats.containsKey(id));
    }
    _earlier?.close();
    notifyListeners();
  }

  void _set(TgAuth next) {
    auth = next;
    notifyListeners();
  }

  // Sign-in.

  void _retireCodeRequest() {
    _codeWait?.cancel();
    _codeWait = null;
    _codeRequestReady = false;
  }

  // TDLib allows email delivery immediately. For a phone challenge it must
  // advertise another supported method and specify a wait in seconds. Keep
  // only the delay, never a phone number, email pattern or code.
  void _offerCodeRequest(Map state, int generation) {
    final seconds = switch (state) {
      {
        '@type': 'authorizationStateWaitEmailCode',
        'code_info': {'@type': 'emailAddressAuthenticationCodeInfo'},
      } =>
        0,
      {
        '@type': 'authorizationStateWaitCode',
        'code_info': {
          '@type': 'authenticationCodeInfo',
          'timeout': final int wait,
          'next_type': {
            '@type':
                'authenticationCodeTypeTelegramMessage' ||
                'authenticationCodeTypeSms' ||
                'authenticationCodeTypeSmsWord' ||
                'authenticationCodeTypeSmsPhrase' ||
                'authenticationCodeTypeCall' ||
                'authenticationCodeTypeMissedCall',
          },
        },
      }
          when wait >= 0 && wait <= 0x7fffffff =>
        wait,
      _ => null,
    };
    if (seconds == null) return;
    if (seconds == 0) {
      _codeRequestReady = true;
      return;
    }
    // One wake-up only exposes the action. Never request a code on a timer.
    _codeWait = Timer(Duration(seconds: seconds), () {
      if (_closed || _loggingOut || generation != _startupGeneration) return;
      _codeWait = null;
      if (_canAuthenticate?.call() == false) return;
      _codeRequestReady = true;
      notifyListeners();
    });
  }

  Future<void> _startupRequest(Map<String, Object?> request) async {
    final generation = _startupGeneration;
    try {
      await engine.send(request);
    } catch (error) {
      // TDLib can advance its authorization state before this reply.
      if (generation == _startupGeneration) _engineUnavailable(error);
    }
  }

  Future<void> _sendParameters() => _startupRequest({
    '@type': 'setTdlibParameters',
    'use_test_dc': false,
    'database_directory': databaseDirectory,
    'files_directory': filesDirectory,
    'database_encryption_key': databaseKey,
    'use_file_database': true,
    'use_chat_info_database': true,
    'use_message_database': true,
    'use_secret_chats': false,
    'api_id': keys.apiId,
    'api_hash': keys.apiHash,
    'system_language_code': languageCode,
    'device_model': 'Conest (unofficial Telegram client)',
    'system_version': 'Conest',
    'application_version': 'Conest',
  });

  Future<void> _authStep(Map<String, Object?> request, {int? revision}) async {
    // A provider can advance to the next challenge before acknowledging
    // the previous request. Serialize only requests for the same challenge.
    final generation = _startupGeneration;
    final manualPhone =
        auth == TgAuth.waitPhone ||
        auth == TgAuth.waitQr ||
        auth == TgAuth.noAccount ||
        (revision != null && canCorrectLoginNumber);
    final resend = request['@type'] == 'resendAuthenticationCode';
    final allowed = switch (request['@type']) {
      'resendAuthenticationCode' => canRequestAnotherCode,
      'setAuthenticationPhoneNumber' => manualPhone,
      'requestQrCodeAuthentication' => manualPhone || auth == TgAuth.waitCode,
      'setAuthenticationEmailAddress' => auth == TgAuth.waitEmail,
      'checkAuthenticationEmailCode' => auth == TgAuth.waitEmailCode,
      'checkAuthenticationCode' => auth == TgAuth.waitCode,
      'checkAuthenticationPassword' => auth == TgAuth.waitPassword,
      _ => false,
    };
    if (_closed ||
        _loggingOut ||
        !allowed ||
        (revision != null && revision != challengeRevision) ||
        _authInFlight == generation ||
        _canAuthenticate?.call() == false) {
      throw StateError('Telegram sign-in changed. Please retry.');
    }
    _authInFlight = generation;
    if (resend) _codeRequestReady = false;
    authError = null;
    try {
      final response = await engine.send(request);
      // The reply and an already queued authorization update can arrive
      // in either order. Dispatch that update before a chained submission
      // checks its expected stage. Never assume a successful reply changed it.
      if (generation == _startupGeneration) await Future<void>.value();
      if (resend &&
          generation == _startupGeneration &&
          !_closed &&
          !_loggingOut) {
        if (response['@type'] != 'ok') throw const TdError(0, 'SIGN_IN_FAILED');
        // Even when TDLib keeps the current prompt, the previous submit
        // callback and any code already typed belong to an older delivery.
        _startupGeneration++;
        notifyListeners();
      }
    } on TdError catch (error) {
      final reason = switch (error.message) {
        'PHONE_NUMBER_INVALID' ||
        'PHONE_NUMBER_BANNED' ||
        'PHONE_CODE_INVALID' ||
        'PHONE_CODE_EXPIRED' ||
        'EMAIL_INVALID' ||
        'EMAIL_CODE_INVALID' ||
        'EMAIL_CODE_EXPIRED' ||
        'PASSWORD_HASH_INVALID' => error.message,
        _ => null,
      };
      if (!_closed &&
          generation == _startupGeneration &&
          _canAuthenticate?.call() != false) {
        // An unknown outcome or provider rate limit needs a new prompt.
        if (resend && error.code > 0 && error.code != 429) {
          _codeRequestReady = true;
        }
        authError = reason;
        notifyListeners();
      }
      throw TdError(error.code, reason ?? 'SIGN_IN_FAILED');
    } finally {
      if (_authInFlight == generation) _authInFlight = null;
    }
  }

  Future<void> submitPhone(String phone, {int? revision}) => _authStep({
    '@type': 'setAuthenticationPhoneNumber',
    'phone_number': phone.trim(),
  }, revision: revision);

  Future<void> submitEmail(int revision, String address) => _authStep({
    '@type': 'setAuthenticationEmailAddress',
    'email_address': address.trim(),
  }, revision: revision);

  Future<void> submitEmailCode(int revision, String code) => _authStep({
    '@type': 'checkAuthenticationEmailCode',
    'code': {'@type': 'emailAddressAuthenticationCode', 'code': code.trim()},
  }, revision: revision);

  Future<void> submitCode(String code, {int? revision}) => _authStep({
    '@type': 'checkAuthenticationCode',
    'code': code.trim(),
  }, revision: revision);

  Future<void> requestAnotherCode(int revision) => _authStep({
    '@type': 'resendAuthenticationCode',
    'reason': {'@type': 'resendCodeReasonUserRequest'},
  }, revision: revision);

  Future<void> submitPassword(String password, {int? revision}) => _authStep({
    '@type': 'checkAuthenticationPassword',
    'password': password,
  }, revision: revision);

  Future<void> requestQrLogin({int? revision}) => _authStep({
    '@type': 'requestQrCodeAuthentication',
    'other_user_ids': <int>[],
  }, revision: revision);

  /// Invalidate a retained chat or sign-in control as soon as the user
  /// leaves this session, even while the service is waiting to close TDLib.
  /// Unlike a TDLib-initiated reconnect, this client cannot become ready again.
  void retireSession() {
    if (_retired || _closed) return;
    _retired = true;
    _loggingOut = true;
    _startupGeneration++;
    onNotificationState?.call(null);
    _resumingLogin = null;
    _login = null;
    _ownName = null;
    _retryChats = null;
    qrLink = null;
    authError = null;
    _earlier?.close();
    _clear();
  }

  /// Ends the session on Telegram's side and clears TDLib's database here.
  /// Share one request, but permit a retry if Telegram rejects it.
  Future<void> logOut() {
    retireSession();
    return _signingOut ??= _logOut().catchError((
      Object error,
      StackTrace stack,
    ) {
      _signingOut = null;
      Error.throwWithStackTrace(error, stack);
    });
  }

  Future<void> _logOut() async {
    if (_closed) throw StateError('Telegram is closed.');
    await engine.send({'@type': 'logOut'});
  }

  // Updates.

  void _onUpdate(Map<String, dynamic> update) {
    if (_closed) return;
    if (_retired) {
      final state = update['authorization_state'];
      if (update['@type'] == 'updateAuthorizationState' &&
          state is Map &&
          const {
            'authorizationStateLoggingOut',
            'authorizationStateClosing',
            'authorizationStateClosed',
          }.contains(state['@type'])) {
        _set(TgAuth.loggedOut);
      }
      return;
    }
    if (_loggingOut && update['@type'] != 'updateAuthorizationState') return;
    if (_memberDirectory?._observeMembership(update) == true) {
      notifyListeners();
    }
    _earlier?._observe(update);
    switch (update['@type']) {
      case 'updateAuthorizationState':
        _onAuthState(update['authorization_state']);
      case 'updateConnectionState':
        _onConnection(update['state']);
      case 'updateFileGenerationStart':
      case 'updateFileGenerationStop':
        _uploads.observe(update);
      case 'updateNewChat':
        if (auth == TgAuth.ready) _putChat(update['chat']);
      case 'updateChatMessageSender':
      case 'updateChatBlockList':
        _invalidatePost(tdDecimalInt(update['chat_id']));
      case 'updateChatTitle':
        final chat = chats[tdDecimalInt(update['chat_id'])];
        _invalidatePost(chat?.id);
        if (chat != null) {
          chat.title = tdText(update['title'], maxTelegramNameChars);
          notifyListeners();
        }
      case 'updateChatLastMessage':
        if (auth != TgAuth.ready) return;
        final chat = chats[tdDecimalInt(update['chat_id'])];
        if (chat != null) {
          final raw = update['last_message'];
          var preview = TgMessage.live(raw, destination: chat.id);
          if (raw != null && preview == null) return;
          if (preview != null) {
            preview = _deletedRow(chat, preview.id) ?? preview;
          }
          _historyTurns.remove(chat.id);
          chat.lastMessage = preview;
          if (preview != null) _withdrawRestricted(preview);
          if (preview != null &&
              preview.sendState == TgSendState.sent &&
              preview.id > (_messages[chat.id]?.lastOrNull?.id ?? 0)) {
            _pendingPreview[chat.id] = preview.id;
            _unreadAnchors.remove(chat.id);
          } else {
            _pendingPreview.remove(chat.id);
          }
          chat.replacePositions(update['positions']);
          notifyListeners();
        }
      case 'updateChatDraftMessage':
      case 'updateChatPosition':
        if (auth != TgAuth.ready) return;
        final chat = chats[tdDecimalInt(update['chat_id'])];
        if (chat == null) return;
        // A server draft can predate local typing. Only its list positions
        // belong here. The local composer keeps ownership of its text.
        final changed = update['@type'] == 'updateChatDraftMessage'
            ? chat.replacePositions(update['positions'])
            : chat.applyPosition(update['position']);
        if (changed) notifyListeners();
      case 'updateChatIsMarkedAsUnread':
      case 'updateChatUnreadMentionCount':
      case 'updateChatUnreadReactionCount':
      case 'updateMessageMentionRead':
      case 'updateMessageUnreadReactions':
        final chat = chats[tdDecimalInt(update['chat_id'])];
        if (bridgeLogin != null && chat != null && chat.applyActivity(update)) {
          notifyListeners();
        }
      case 'updateChatReadOutbox':
        final chat = chats[tdDecimalInt(update['chat_id'])];
        if (bridgeLogin != null && chat != null && chat.applyOutbox(update)) {
          notifyListeners();
        }
      case 'updateChatReadInbox':
        final chat = chats[tdDecimalInt(update['chat_id'])];
        if (chat != null && chat.applyInbox(update)) {
          _noteHistoryChange(chat.id);
          onNotificationState?.call(chat.id);
          notifyListeners();
        }
      case 'updateBasicGroup':
      case 'updateSupergroup':
        final basic = update['@type'] == 'updateBasicGroup';
        final data = update[basic ? 'basic_group' : 'supergroup'];
        if (bridgeLogin != null && data is Map) {
          final group = (basic
              ? _basicGroups
              : _supergroups)[tdDecimalInt(data['id'])];
          if (group != null && identical(chats[group.id], group)) {
            _invalidatePost(group.id);
            _applyGroupRole(group, data);
          }
        }
      case 'updateChatHasProtectedContent':
        final chatId = tdDecimalInt(update['chat_id']);
        if (chatId == null || chatId == 0) return;
        final protected = update['has_protected_content'] != false;
        if (protected) onWithdrawChat?.call(chatId);
        final chat = chats[chatId];
        if (chat != null && chat.hasProtectedContent != protected) {
          chat.hasProtectedContent = protected;
          notifyListeners();
        }
      case 'updateChatPermissions':
        final chat = chats[tdDecimalInt(update['chat_id'])];
        _invalidatePost(chat?.id);
        final permissions = update['permissions'];
        if (chat != null && permissions is Map) {
          _roleRequests[chat] = null;
          if (chat.restrictPermissions(permissions)) {
            _uploads.checkCurrent();
            notifyListeners();
          }
        }
      case 'updateChatNotificationSettings':
        final chat = chats[tdDecimalInt(update['chat_id'])];
        if (chat != null) {
          chat.muted = TgChat.parse({
            'id': chat.id,
            'notification_settings': update['notification_settings'],
          }, selfUserId: selfUserId)!.muted;
          onNotificationState?.call(chat.id);
          notifyListeners();
        }
      case 'updateNotificationGroup':
      case 'updateNotification':
        if (bridgeLogin != null) onNotification?.call(update);
      case 'updateChatFolders':
        final raw = update['chat_folders'];
        if (auth != TgAuth.ready || raw is! List) return;
        final seen = <int>{};
        final next = <TgFolder>[];
        for (final data in raw.take(TelegramPositions.maxFolders)) {
          final folder = TgFolder.parse(data);
          if (folder != null && seen.add(folder.id)) next.add(folder);
        }
        folders = next;
        _completeLists.removeWhere((key) => key.startsWith('folder:'));
        _failedLists.removeWhere((key) => key.startsWith('folder:'));
        notifyListeners();
      case 'updateUser':
        final data = update['user'];
        if (_reviewedPosts.isNotEmpty && data is Map) {
          _invalidatePost(tdDecimalInt(data['id']));
        }
        _putUser(data);
      case 'updateNewMessage':
        if (auth != TgAuth.ready) return;
        final message = TgMessage.live(update['message']);
        if (message != null) _addMessage(message, live: true);
      case 'updateMessageContentOpened':
        final chat = tdDecimalInt(update['chat_id']);
        final message = tdDecimalInt(update['message_id']);
        if (bridgeLogin == null ||
            chat == null ||
            message == null ||
            message <= 0) {
          return;
        }
        bool unopened(TgMessage row) =>
            (row.content.kind == TgContentKind.voice ||
                row.content.kind == TgContentKind.videoNote) &&
            !row.selfDestruct &&
            !row.content.secret &&
            row.content.noteOpened != true;
        _changeMessage(
          chat,
          message,
          (row) => unopened(row)
              ? row.copyWith(
                  content: row.content.withFile(
                    row.content.file,
                    listened: row.content.kind == TgContentKind.voice
                        ? true
                        : null,
                    viewed: row.content.kind == TgContentKind.videoNote
                        ? true
                        : null,
                  ),
                )
              : row,
          previewIf: unopened,
        );
      case 'updateMessageContent':
        final chat = tdDecimalInt(update['chat_id']);
        final message = tdDecimalInt(update['message_id']);
        if (chat == null || message == null) return;
        onWithdrawMessage?.call(chat, message);
        _changeMessage(
          chat,
          message,
          (message) =>
              message.copyWith(content: TgContent.parse(update['new_content'])),
          previewContent: true,
        );
      case 'updateMessageEdited':
        final date = tdDecimalInt(update['edit_date']);
        final editedAt = date == null ? null : tdDateTime(date);
        if (date != null && editedAt == null) break;
        final chat = tdDecimalInt(update['chat_id']);
        final message = tdDecimalInt(update['message_id']);
        if (chat == null || message == null) return;
        onWithdrawMessage?.call(chat, message);
        _changeMessage(
          chat,
          message,
          (message) => message.copyWith(editedAt: editedAt),
        );
      case 'updateMessageIsPinned':
        final chat = tdDecimalInt(update['chat_id']);
        final message = tdDecimalInt(update['message_id']);
        final pinned = update['is_pinned'];
        if (pinned is! bool ||
            chat == null ||
            !_savedChat(chats[chat]) ||
            message == null ||
            message <= 0 ||
            message > TelegramPolicy.maxUser) {
          return;
        }
        bool changed(TgMessage row) => row.isPinned != pinned;
        _changeMessage(
          chat,
          message,
          (row) => changed(row) ? row.copyWith(isPinned: pinned) : row,
          previewIf: changed,
        );
      case 'updateChatAvailableReactions':
        final chat = chats[tdDecimalInt(update['chat_id'])];
        if (chat != null) _reactionVersion[chat] = Object();
      case 'updateActiveEmojiReactions':
        _emojiVersion = Object();
      case 'updateMessageInteractionInfo':
        final (counts, mine) = TgMessage.parseReactions(
          update['interaction_info'],
        );
        _changeMessage(
          tdDecimalInt(update['chat_id']),
          tdDecimalInt(update['message_id']),
          (message) => message.copyWith(
            reactions: counts,
            myReactions: mine,
            replyCount: TgMessage.parseReplyCount(update['interaction_info']),
          ),
        );
      case 'updateDeleteMessages':
        _onDeleted(update);
      case 'updateMessageSendSucceeded':
      case 'updateMessageSendFailed':
        _onSendUpdate(
          update,
          failed: update['@type'] == 'updateMessageSendFailed',
        );
      case 'updateFile':
        _onFile(update['file']);
    }
  }

  void _onSendUpdate(Map<String, dynamic> update, {required bool failed}) {
    // Keep early rows while getMe resolves the ready database. They remain
    // invisible and cannot relay until its actor is confirmed.
    if (auth != TgAuth.ready) return;
    final raw = update['message'];
    if (raw is! Map || raw['@type'] != 'message') return;
    final old = tdDecimalInt(update['old_message_id']);
    final source = tdDecimalInt(raw['chat_id']);
    final id = tdDecimalInt(raw['id']);
    if (old == null || source == null || id == null) return;
    final destination = update.containsKey('chat_id')
        ? tdDecimalInt(update['chat_id']) ?? 0
        : source;
    final rows = _messages[source];
    final chat = chats[source];
    final last = chat?.lastMessage;
    final index = rows == null ? 0 : _position(rows, old);
    final prior = rows != null && index < rows.length ? rows[index] : null;
    bool pending(TgMessage? row) =>
        row != null &&
        row.chatId == source &&
        row.id == old &&
        row.outgoing &&
        (row.sendState == TgSendState.sending ||
            !failed && row.sendState == TgSendState.failed);
    final cached = pending(prior);
    var existing = TelegramFinalCopy.absent;
    if (!failed && rows != null && !(id == old && cached)) {
      final at = id == old ? index : _position(rows, id);
      if (at < rows.length && rows[at].id == id) {
        final finalRow = rows[at];
        existing = finalRow.outgoing && finalRow.sendState == TgSendState.sent
            ? TelegramFinalCopy.sent
            : TelegramFinalCopy.conflict;
      }
    }
    final plan = TelegramMessageUpdate.decide(
      kind: failed ? TelegramUpdateKind.failure : TelegramUpdateKind.success,
      destination: destination,
      chat: source,
      id: id,
      localId: old,
      outgoing: raw['is_outgoing'] == true,
      sendingState: raw['sending_state'],
      scheduled: raw['scheduling_state'] != null,
      cached: cached,
      preview: pending(last),
      existing: existing,
    );
    if (!plan.accepted) return;
    final message = TgMessage.parse(raw);
    if (message == null) return;
    if (plan.changeCached) {
      if (failed) {
        rows![index] = prior!.copyWith(sendState: TgSendState.failed);
      } else {
        _fileChanged(rows!.removeAt(index), null);
      }
    }
    if (plan.changePreview) {
      // The final ID can be lower than the temporary ID. Compare against
      // the remaining timeline, including intervening messages.
      chat!.lastMessage = failed
          ? identical(last, prior)
                ? rows![index]
                : last!.copyWith(sendState: TgSendState.failed)
          : rows?.lastOrNull;
    }
    if (plan.changeCached || plan.changePreview) _noteHistoryChange(source);
    _finishDraft(source, old, failed: failed);
    if (plan.publish) {
      _addMessage(message, live: true);
    } else if (!_closed && (plan.changeCached || plan.changePreview)) {
      notifyListeners();
    }
  }

  Iterable<Object?> _list(Object? value) =>
      value is List ? value.take(256) : const [];

  void _onConnection(Object? state) {
    if (state is! Map) return;
    final next = switch (state['@type']) {
      'connectionStateWaitingForNetwork' => TelegramConnection.offline,
      'connectionStateConnectingToProxy' ||
      'connectionStateConnecting' => TelegramConnection.connecting,
      'connectionStateUpdating' => TelegramConnection.syncing,
      'connectionStateReady' => TelegramConnection.online,
      _ => TelegramConnection.unknown,
    };
    if (next == _connection) return;
    _connection = next;
    if (next == TelegramConnection.offline) _recovery.disconnected();
    if (next == TelegramConnection.online &&
        _recovery.connected() &&
        _recoverChats()) {
      return;
    }
    notifyListeners();
  }

  void _onAuthState(Object? state) {
    _retireCodeRequest();
    _memberDirectory?.close();
    _namesInView.clear();
    _recovery = TelegramRecovery();
    for (final group in _supergroups.values.followedBy(_basicGroups.values)) {
      group.retireRole();
      _roleRequests[group] = null;
    }
    _uploads.retire();
    // A superseded first getMe never established who owned early rows,
    // even those already joined by updateNewChat. Confirmed caches still
    // follow the usual actor check in _afterReady.
    if (auth == TgAuth.ready) {
      if (_cachedActor == 0) {
        _clear();
      } else {
        _retireFileWindows();
      }
    }
    _drafts.clear();
    _resetListPages();
    _retryChats = null;
    _login = null;
    onNotificationState?.call(null);
    authError = null;
    qrLink = null;
    // A temporary stop may resume directly into ready. Any challenge,
    // revocation or unknown transition breaks that continuity.
    final previous = _resumingLogin;
    final fields = state is Map ? state : const {};
    final type = fields['@type'];
    if (type != 'authorizationStateWaitTdlibParameters' &&
        type != 'authorizationStateWaitEncryptionKey') {
      _resumingLogin = null;
      if (type != 'authorizationStateReady' || previous == null) {
        _pausedDrafts = null;
      }
    } else if (previous == null) {
      _pausedDrafts = null;
    }
    _fileLocations.clear();
    _ownName = null;
    _historyTurns.clear();
    _unreadAnchors.clear();
    final generation = ++_startupGeneration;
    switch (type) {
      case 'authorizationStateWaitTdlibParameters':
        _set(TgAuth.starting);
        unawaited(_sendParameters());
      case 'authorizationStateWaitEncryptionKey':
        _set(TgAuth.starting);
        unawaited(
          _startupRequest({
            '@type': 'checkDatabaseEncryptionKey',
            'encryption_key': databaseKey,
          }),
        );
      case 'authorizationStateWaitPhoneNumber':
        qrLink = null;
        _set(TgAuth.waitPhone);
      case 'authorizationStateWaitOtherDeviceConfirmation':
        final link = fields['link'];
        if (link is String &&
            link.length <= 512 &&
            RegExp(
              r'^tg://login\?token=[A-Za-z0-9_-]+={0,2}$',
            ).hasMatch(link)) {
          qrLink = link;
          _set(TgAuth.waitQr);
        } else {
          // A truncated or malformed link cannot authenticate the user.
          _set(TgAuth.waitPhone);
        }
      case 'authorizationStateWaitEmailAddress':
        _set(TgAuth.waitEmail);
      case 'authorizationStateWaitEmailCode':
        _offerCodeRequest(fields, generation);
        _set(TgAuth.waitEmailCode);
      case 'authorizationStateWaitCode':
        _offerCodeRequest(fields, generation);
        _set(TgAuth.waitCode);
      case 'authorizationStateWaitPassword':
        _set(TgAuth.waitPassword);
      case 'authorizationStateWaitRegistration':
        // Log in only: a number without an account is not signed up here.
        _set(TgAuth.noAccount);
      case 'authorizationStateReady':
        selfUserId = 0;
        selfName = '';
        _loggingOut = false;
        _set(TgAuth.ready);
        unawaited(_afterReady(generation, previous));
      case 'authorizationStateLoggingOut':
        _loggingOut = true;
        _set(TgAuth.loggedOut);
      default:
        // A terminated engine cannot accept another sign-in. A malformed
        // or unsupported challenge must also retire its previous login.
        _loggingOut = true;
        _clear();
        _set(_closed ? TgAuth.closed : TgAuth.loggedOut);
    }
  }

  void _clear() {
    _retireCodeRequest();
    _pausedDrafts = null;
    _uploads.retire();
    _drafts.clear();
    _resetListPages();
    chats.clear();
    _namesInView.clear();
    _privateByUser.clear();
    _supergroups.clear();
    _basicGroups.clear();
    _fileLocations.clear();
    _fileIndex.clear();
    _orphanChats.clear();
    _messages.clear();
    _pendingPreview.clear();
    userNames.clear();
    botUsers.clear();
    _cachedActor = 0;
    files.clear();
    _fullyLoaded.clear();
    _historyTurns.clear();
    _unreadAnchors.clear();
    folders = const [];
    selfUserId = 0;
    selfName = '';
  }

  bool _startupCurrent(int generation) =>
      !_closed &&
      !_loggingOut &&
      generation == _startupGeneration &&
      auth == TgAuth.ready;

  bool _recoverChats() {
    final retry = _retryChats;
    if (retry == null || retryChats == null || !canAutoRecover) return false;
    retry(automatic: true);
    return !identical(retry, _retryChats);
  }

  // The authorization generation binds even a first getMe that has not
  // established the account yet. No sign-in or outgoing action is retried.
  void _offerChatRetry(
    int generation,
    Future<void> Function(bool automatic) action, {
    bool transient = false,
  }) {
    final actor = selfUserId;
    void retry({bool automatic = false}) {
      if (!identical(retryChats, retry) ||
          !_startupCurrent(generation) ||
          selfUserId != actor) {
        return;
      }
      _beginListRequest();
      if (_startupCurrent(generation) && selfUserId == actor) {
        unawaited(action(automatic));
      }
    }

    _retryChats = retry;
    if (!transient) {
      _recovery.finish();
    } else if (_recovery.failed() && _recoverChats()) {
      return;
    }
    notifyListeners();
  }

  Future<void> _afterReady(
    int generation,
    TelegramBridgeLogin? previous, {
    bool automatic = false,
  }) async {
    bool current() => _startupCurrent(generation);
    if (!current()) return;
    Future<void> resume(bool auto) =>
        _afterReady(generation, null, automatic: auto);
    if (automatic && !canAutoRecover) {
      _offerChatRetry(generation, resume);
      return;
    }
    _recovery.start(offline: _connection == TelegramConnection.offline);
    try {
      final me = await engine.send({'@type': 'getMe'});
      if (!current()) return;
      final actor = tdDecimalInt(me['id']) ?? 0;
      final confirmed =
          me['@type'] == 'user' && actor > 0 && actor <= TelegramPolicy.maxUser;
      if (_cachedActor != 0 && (!confirmed || _cachedActor != actor)) _clear();
      if (!confirmed) {
        _pausedDrafts = null;
        _offerChatRetry(generation, resume);
        return;
      }
      selfUserId = actor;
      _cachedActor = actor;
      final saved = _privateByUser.remove(actor);
      if (saved != null && identical(chats[saved.id], saved)) {
        saved.confirmSavedMessages(actor);
      }
      _login = TelegramBridgeLogin._(selfUserId, previous);
      final paused = _pausedDrafts;
      if (paused != null) {
        if (!paused._claim(previous, this)) {
          _pausedDrafts = null;
        } else {
          // A cached chat may precede the reply to getMe.
          for (final id in paused._rows.keys.toList(growable: false)) {
            final chat = chats[id];
            if (chat != null) _resumeDraft(chat);
          }
        }
      }
      selfName = '';
      _putUser(me, own: true);
      if (!current()) return;
    } catch (error) {
      if (!current()) return;
      _pausedDrafts = null;
      log?.call('Telegram: loading chats failed (${error.runtimeType}).');
      _offerChatRetry(
        generation,
        resume,
        transient: TelegramRecovery.transient(error),
      );
      return;
    }
    await _loadChatLists(generation, const [
      'main',
      'archive',
    ], automatic: automatic);
  }

  void _beginListRequest() {
    _recovery.finish();
    _nextListPage = null;
    _retryChats = null;
    notifyListeners();
  }

  Future<_ListResult> _requestChatList(String list, {TgFolder? folder}) async {
    final remaining = maxTelegramChats - chats.length;
    if (remaining <= 0) return _ListResult.failed;
    try {
      final answer = await engine.send({
        '@type': 'loadChats',
        'chat_list': TgChat.listJson(list, folder: folder),
        'limit': remaining > 100 ? 100 : remaining,
      });
      return answer['@type'] == 'ok' ? _ListResult.loaded : _ListResult.failed;
    } on TdError catch (error) {
      // TDLib answers 404 once everything in this list is loaded.
      if (error.code == 404) return _ListResult.complete;
      return TelegramRecovery.transient(error)
          ? _ListResult.transient
          : _ListResult.failed;
    } catch (_) {
      return _ListResult.failed;
    }
  }

  Future<void> _loadChatLists(
    int generation,
    List<String> lists, {
    bool automatic = false,
  }) async {
    final actor = selfUserId;
    final failed = <String>[];
    _recovery.start(offline: _connection == TelegramConnection.offline);
    var transient = true;
    for (final list in lists) {
      if (automatic && !canAutoRecover) {
        transient = false;
        failed.add(list);
        continue;
      }
      final result = await _requestChatList(list);
      if (!_startupCurrent(generation) || selfUserId != actor) return;
      if (result == _ListResult.complete) _completeLists.add(list);
      if (result == _ListResult.failed) transient = false;
      if (result == _ListResult.failed || result == _ListResult.transient) {
        failed.add(list);
      }
    }
    _offerListControls(generation, failed, transient: transient);
  }

  void _offerListControls(
    int generation,
    List<String> missing, {
    bool transient = false,
  }) {
    _nextListPage = _ListTurn(missing);
    if (missing.isEmpty) {
      _recovery.finish();
      notifyListeners();
    } else {
      _offerChatRetry(
        generation,
        (auto) => _loadChatLists(generation, missing, automatic: auto),
        transient: transient,
      );
    }
  }

  void _resetListPages() {
    _dialogs.resetOrder();
    _nextListPage = null;
    _completeLists.clear();
    _failedLists.clear();
  }

  /// One explicit page across all tabs at a time. TDLib delivers chats
  /// through its ordinary updates. Neither a search query nor a read
  /// request belongs in this operation.
  ({bool retry, VoidCallback run})? nextChatPage(String list) {
    final login = bridgeLogin;
    final turn = _nextListPage;
    if (login == null ||
        turn == null ||
        turn.missing.contains(list) ||
        chats.length >= maxTelegramChats ||
        _completeLists.contains(list)) {
      return null;
    }
    final folder = list.startsWith('folder:')
        ? folders.where((f) => f.id > 0 && f.key == list).firstOrNull
        : null;
    if (folder == null && list != 'main' && list != 'archive') return null;
    bool currentFolder() => folder == null || folders.contains(folder);
    Future<void> load() async {
      if (chats.length >= maxTelegramChats ||
          !identical(turn, _nextListPage) ||
          !identical(login, bridgeLogin) ||
          !currentFolder()) {
        return;
      }
      _failedLists.remove(list);
      _beginListRequest();
      if (!identical(login, bridgeLogin)) return;
      if (currentFolder()) {
        final result = await _requestChatList(list, folder: folder);
        if (!identical(login, bridgeLogin)) return;
        if (currentFolder()) {
          if (result == _ListResult.complete) _completeLists.add(list);
          if (result == _ListResult.failed || result == _ListResult.transient) {
            _failedLists.add(list);
          }
        }
      }
      _offerListControls(_startupGeneration, turn.missing);
    }

    return (retry: _failedLists.contains(list), run: () => unawaited(load()));
  }

  void _putUser(Object? user, {bool own = false}) {
    if (user is! Map) return;
    final id = tdDecimalInt(user['id']);
    if (id == null || id <= 0 || id > TelegramPolicy.maxUser) {
      // A malformed spelling must not preserve a previously verified
      // account name when the sender could be this login.
      if (_ownName != null && tdInt(user['id']) == selfUserId) {
        _ownName = null;
        notifyListeners();
      }
      return;
    }
    final priorProof = _ownName?.revision;
    final name = [
      tdText(user['first_name'], 100),
      tdText(user['last_name'], 100),
    ].where((part) => part.isNotEmpty).join(' ');
    if (id == selfUserId && (own || _ownName?.actor == id)) {
      selfName = name;
      final valid =
          user['@type'] == 'user' &&
          (user['id'] == id || user['id'] == id.toString());
      if (!valid) {
        _ownName = null;
      } else if (_ownName?.name != name) {
        _ownName = (actor: id, name: name, revision: Object());
      }
    }
    final type = user['type'];
    final botChanged = type is Map && type['@type'] == 'userTypeBot'
        ? botUsers.length < 20000 && botUsers.add(id)
        : botUsers.remove(id);
    final old = userNames[id];
    final changed = old != name && (old != null || userNames.length < 20000);
    if (changed) userNames[id] = name;
    final chat = _privateByUser[id];
    var refresh = own || !identical(priorProof, _ownName?.revision);
    if (chat != null && identical(chats[chat.id], chat)) {
      if (name.isNotEmpty && chat.title != name) {
        chat.title = name;
        refresh = true;
      }
      if (botChanged) refresh = true;
    }
    if (refresh) notifyListeners();
    if (changed && (old ?? '') != name) _namesInView[id]?.changed();
  }

  void _forgetChat(TgChat chat) {
    if (identical(_privateByUser[chat.userId], chat)) {
      _privateByUser.remove(chat.userId);
    }
    if (identical(_supergroups[chat.supergroupId], chat)) {
      _supergroups.remove(chat.supergroupId);
    }
    if (identical(_basicGroups[chat.basicGroupId], chat)) {
      _basicGroups.remove(chat.basicGroupId);
    }
    _roleRequests[chat] = null;
  }

  Future<void> refreshChannelRole(TgChat chat) async {
    if (chat.kind == TgChatKind.channel) await refreshGroupRole(chat);
  }

  /// TDLib chat defaults describe ordinary members only. A role update
  /// supersedes a pending lookup even when the new permissions are identical.
  Future<void> refreshGroupRole(TgChat chat) async {
    final login = bridgeLogin;
    final basic = chat.basicGroupId > 0;
    final group = basic
        ? _basicGroups[chat.basicGroupId]
        : _supergroups[chat.supergroupId];
    if (login == null ||
        !identical(group, chat) ||
        !identical(chats[chat.id], chat)) {
      return;
    }
    final turn = Object();
    _roleRequests[chat] = turn;
    Map? answer;
    try {
      answer = await engine.send(
        basic
            ? {'@type': 'getBasicGroup', 'basic_group_id': chat.basicGroupId}
            : {'@type': 'getSupergroup', 'supergroup_id': chat.supergroupId},
      );
    } catch (_) {
      // No new authority. Drop any override of the room defaults.
    }
    if (identical(_roleRequests[chat], turn) &&
        identical(bridgeLogin, login) &&
        identical(chats[chat.id], chat)) {
      _applyGroupRole(chat, answer);
    }
  }

  void _applyGroupRole(TgChat chat, Map? data) {
    _roleRequests[chat] = null;
    final channel = chat.kind == TgChatKind.channel;
    final actual = data ?? const {};
    final valid = chat.basicGroupId > 0
        ? actual['@type'] == 'basicGroup' &&
              tdDecimalInt(actual['id']) == chat.basicGroupId
        : actual['@type'] == 'supergroup' &&
              tdDecimalInt(actual['id']) == chat.supergroupId &&
              actual['is_channel'] == channel &&
              actual['is_direct_messages_group'] != true;
    final inactive =
        chat.basicGroupId > 0 &&
        (actual['is_active'] == false ||
            (tdDecimalInt(actual['upgraded_to_supergroup_id']) ?? 0) > 0);
    final status = valid && !inactive ? actual['status'] : null;
    final role = TelegramRole.parse(status);
    final member = channel && role != TelegramRole.absent;
    if (chat.channelMember && !member && identical(_earlier?.chat, chat)) {
      // Retire both the visible page and any in-flight history request.
      _earlier?.close();
    }
    final administrator = channel && role.administratorOrOwner;
    if (channel && !administrator && identical(_memberDirectory?.group, chat)) {
      _memberDirectory?.close();
    }
    if (!valid) {
      chat.retireRole();
      if (channel) _pausedDrafts?._rows.remove(chat.id);
      _uploads.checkCurrent();
      notifyListeners();
      return;
    }
    final publisher = switch (status) {
      {
        '@type': 'chatMemberStatusAdministrator',
        'rights': {
          '@type': 'chatAdministratorRights',
          'can_post_messages': true,
        },
      } =>
        true,
      _ => false,
    };
    final changed = chat.applyRole(
      role.code,
      status is Map ? status['permissions'] : null,
      publisher: publisher,
    );
    if (channel) _resumeDraft(chat, roleKnown: true);
    if (!changed &&
        chat.channelMember == member &&
        chat.channelAdministrator == administrator) {
      return;
    }
    chat.channelMember = member;
    chat.channelAdministrator = administrator;
    _uploads.checkCurrent();
    notifyListeners();
  }

  void _putChat(Object? json) {
    if (json is! Map || json['@type'] != 'chat') return;
    final id = tdDecimalInt(json['id']);
    if (id == null ||
        id == 0 ||
        id < -TelegramPolicy.maxUser ||
        id > TelegramPolicy.maxUser) {
      return;
    }
    final chat = TgChat.parse(
      json,
      selfUserId: selfUserId,
      previous: chats[id],
    );
    if (chat != null) _storeChat(chat);
  }

  void _storeChat(TgChat chat) {
    final previous = chats[chat.id];
    if (previous != null) _forgetChat(previous);
    if (chat.kind == TgChatKind.private && chat.userId > 0) {
      _privateByUser[chat.userId] = chat;
    }
    if (chat.supergroupId > 0) _supergroups[chat.supergroupId] = chat;
    if (chat.basicGroupId > 0) _basicGroups[chat.basicGroupId] = chat;
    if (previous?.kind != chat.kind ||
        previous?.userId != chat.userId ||
        previous?.basicGroupId != chat.basicGroupId ||
        previous?.supergroupId != chat.supergroupId) {
      _drafts.remove(chat.id);
    }
    if (chats.length >= maxTelegramChats && !chats.containsKey(chat.id)) {
      final removed = TelegramEviction.choose(
        chats,
        drafts: _drafts,
        active: {
          ..._historyTurns.keys,
          for (final request in _changing) request.$2,
          ?_memberDirectory?.group?.id,
          ?_earlier?.chat.id,
          ?_uploads.activeChat,
        },
      );
      final old = chats.remove(removed);
      if (old != null) _forgetChat(old);
      _drafts.remove(removed);
      onNotificationState?.call(removed);
      _discardHistory(removed);
    }
    if (chat.kind == TgChatKind.saved && chat.title.isEmpty) {
      chat.title = 'Saved Messages';
    }
    _noteHistoryChange(chat.id);
    _pendingPreview.remove(chat.id);
    if (_orphanChats.remove(chat.id)) {
      final window = _messages[chat.id];
      if (window != null &&
          window.isNotEmpty &&
          (chat.lastMessage?.id ?? 0) > window.last.id) {
        _partialHistory[window] = true;
      }
    }
    chats[chat.id] = chat;
    _resumeDraft(chat);
    if (!chat.supportsExport) onWithdrawChat?.call(chat.id);
    final preview = chat.lastMessage;
    if (preview != null && preview.chatId == chat.id) {
      _withdrawRestricted(preview);
    }
    _uploads.checkCurrent();
    onNotificationState?.call(chat.id);
    if (_memberDirectory?.current == false) _memberDirectory?.close();
    if (_earlier?.current == false) _earlier?.close();
    notifyListeners();
  }

  // File IDs and local paths do not survive a fresh authorization, even
  // for the same actor. Reload affected windows from TDLib on next open.
  void _retireFileWindows() {
    _fileLocations.clear();
    final affected =
        _fileIndex.lookup(null) ??
        [
          for (final entry in _messages.entries)
            if (entry.value.any((row) => row.content.file != null)) entry.key,
        ];
    _fileIndex.clear();
    for (final id in affected) {
      _discardHistory(id);
    }
    for (final chat in chats.values) {
      final last = chat.lastMessage;
      if (last != null && last.content.file != null) {
        chat.lastMessage = last.copyWith(content: last.content.withFile(null));
      }
    }
    files.clear();
  }

  void _discardHistory(int id) {
    for (final row in _messages[id] ?? const <TgMessage>[]) {
      if (_fileLocations.isEmpty) break;
      _fileLocations.remove(row.content.file?.id);
    }
    _fileIndex.replace(id, const []);
    _messages.remove(id);
    _pendingPreview.remove(id);
    _fullyLoaded.remove(id);
    _noteHistoryChange(id);
  }

  void _discardOldestOrphan() {
    final id = _orphanChats.first;
    _orphanChats.remove(id);
    if (!chats.containsKey(id)) _discardHistory(id);
  }

  void _relay(TgMessage message) {
    if (bridgeLogin == null ||
        message.id <= 0 ||
        message.scheduled ||
        message.sendState != TgSendState.sent) {
      return;
    }
    final chat = chats[message.chatId];
    if (chat == null) return;
    if (!chat.access(message).bridge) return;
    onLiveMessage?.call(message, chat);
  }

  /// History is ordered by unique message id. The usual live append
  /// takes one comparison, and late rows need only a binary search.
  static int _position(List<TgMessage> rows, int id) {
    if (rows.isEmpty || rows.last.id < id) return rows.length;
    var low = 0;
    var high = rows.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (rows[mid].id < id) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  // A late TDLib preview can refer to an incoming message whose permanent
  // deletion has already reached the chat. Never restore its old content.
  TgMessage? _deletedRow(TgChat chat, int id) {
    final last = chat.lastMessage;
    if (last != null &&
        last.id == id &&
        last.content.kind == TgContentKind.deleted) {
      return last;
    }
    final rows = _messages[chat.id];
    if (rows == null) return null;
    final index = _position(rows, id);
    if (index >= rows.length) return null;
    final row = rows[index];
    return row.id == id && row.content.kind == TgContentKind.deleted
        ? row
        : null;
  }

  void _withdrawRestricted(TgMessage message) {
    if (!message.canBeSaved || message.selfDestruct || message.content.secret) {
      onWithdrawMessage?.call(message.chatId, message.id);
    }
  }

  void _addMessage(TgMessage message, {bool live = false}) {
    _withdrawRestricted(message);
    // TDLib publishes scheduled updates ahead of delivery. They belong
    // only in the schedule and cannot move read boundaries or previews.
    if (message.scheduled) return;
    final current = chats[message.chatId];
    final known = current != null;
    final preview = current?.lastMessage;
    if (preview != null &&
        preview.id == message.id &&
        preview.content.kind == TgContentKind.deleted) {
      return;
    }
    if (!known &&
        _orphanChats.add(message.chatId) &&
        _orphanChats.length > _orphanLimit) {
      _discardOldestOrphan();
    }
    _noteHistoryChange(message.chatId);
    final pending = _pendingPreview[message.chatId];
    if (pending != null && message.id >= pending) {
      _pendingPreview.remove(message.chatId);
    }
    final list = _messages.putIfAbsent(message.chatId, () => []);
    final index = _position(list, message.id);
    if (index < list.length && list[index].id == message.id) {
      if (list[index].content.kind == TgContentKind.deleted) return;
      _fileChanged(list[index], message);
      list[index] = message;
    } else {
      _fileChanged(null, message);
      list.insert(index, message);
      // Pending outgoing messages are relayed once, when they are sent.
      if (live && known && message.sendState == TgSendState.sent) {
        _relay(message);
      }
      final limit = known ? maxTelegramMessagesPerChat : _orphanPage;
      while (list.length > limit) {
        if (!known) _partialHistory[list] = true;
        _fullyLoaded.remove(message.chatId);
        _fileChanged(list.removeAt(0), null);
      }
    }
    final chat = chats[message.chatId];
    if (chat != null &&
        (chat.lastMessage == null || message.id >= chat.lastMessage!.id)) {
      chat.lastMessage = message;
    }
    notifyListeners();
  }

  void _changeMessage(
    int? chatId,
    int? messageId,
    TgMessage Function(TgMessage message) change, {
    bool previewContent = false,
    bool Function(TgMessage)? previewIf,
  }) {
    // A changed row may be on the pending page but outside the cache.
    if (chatId != null) _historyTurns.remove(chatId);
    final list = chatId == null ? null : _messages[chatId];
    final index = list != null && messageId != null
        ? _position(list, messageId)
        : -1;
    if (list == null ||
        index < 0 ||
        index == list.length ||
        list[index].id != messageId) {
      // Unopened chats have a preview independent of the history window.
      if ((!previewContent && previewIf == null) ||
          auth != TgAuth.ready ||
          selfUserId <= 0) {
        return;
      }
      final chat = chats[chatId];
      final last = chat?.lastMessage;
      if (last == null ||
          last.chatId != chatId ||
          last.id != messageId ||
          last.content.kind == TgContentKind.deleted ||
          (previewIf != null && !previewIf(last))) {
        return;
      }
      chat!.lastMessage = change(last);
      notifyListeners();
      return;
    }
    if (list[index].content.kind == TgContentKind.deleted) {
      return;
    }
    final next = change(list[index]);
    if (identical(next, list[index])) return;
    if (chatId != null) _noteHistoryChange(chatId);
    _fileChanged(list[index], next);
    list[index] = next;
    final chat = chats[chatId];
    if (chat?.lastMessage?.id == messageId) chat!.lastMessage = list[index];
    notifyListeners();
  }

  void _onDeleted(Map<String, dynamic> update) {
    // A TDLib cache eviction does not revoke a message.
    if (update['is_permanent'] != true || update['from_cache'] == true) return;
    final chatId = tdDecimalInt(update['chat_id']);
    final raw = update['message_ids'];
    if (chatId == null ||
        chatId == 0 ||
        chatId < -TelegramPolicy.maxUser ||
        chatId > TelegramPolicy.maxUser ||
        raw is! List) {
      return;
    }

    final generation = _startupGeneration;
    final rows = _messages[chatId] ?? const <TgMessage>[];
    final chat = chats[chatId];
    final ids = <int>{};
    var changed = false;
    void consume() {
      _noteHistoryChange(chatId);
      // Discarding an unsuccessful attempt doesn't delete the user's draft.
      final draft = _drafts[chatId];
      if (draft != null && ids.contains(draft._failedId)) {
        draft._failedId = null;
      }
      if (ids.contains(_pendingPreview[chatId])) {
        _pendingPreview.remove(chatId);
      }
      final preview = chat?.lastMessage;
      final current =
          preview?.chatId == chatId && auth == TgAuth.ready && selfUserId > 0;
      final plan = TelegramDeletions.apply(
        rows,
        ids,
        preview: current ? preview : null,
        notices: mods.deletedNotice,
        onFileRemoved: (row) => _fileChanged(row, null),
      );
      if (current) chat!.lastMessage = plan.preview;
      changed |= plan.changed;
      final withdraw = onWithdrawMessage;
      if (withdraw != null) {
        for (final id in ids) {
          if (_closed || _retired || _startupGeneration != generation) return;
          withdraw(chatId, id);
        }
      }
      ids.clear();
    }

    // A deletion can span the full history window, a pending bridge batch
    // or an unseen preview. Bound temporary storage without dropping its tail.
    for (final item in raw) {
      final id = tdDecimalInt(item);
      if (id == null || id <= 0 || id > TelegramPolicy.maxUser) continue;
      ids.add(id);
      if (ids.length == TelegramDeletions.batch) {
        consume();
        if (_closed || _retired || _startupGeneration != generation) return;
      }
    }
    if (ids.isNotEmpty) consume();
    if (changed && !_closed && !_retired && _startupGeneration == generation) {
      notifyListeners();
    }
  }

  void _onFile(Object? json, {TgFile? initial}) {
    if (bridgeLogin == null || json is! Map) return;
    final id = tdDecimalInt(json['id']);
    if (id == null || id <= 0) return;
    final previous = files[id];
    final next = (previous ?? initial ?? TgFile(id: id)).withProgress(json);
    files[id] = next;
    // An identical event can still reach a newly loaded row or a pending
    // history page. Preserve existing controls when nothing visible changed.
    final changed = _refreshFileRows(id, next);
    _earlier?._context?.media._observe(next);
    if (changed || !identical(previous, next)) notifyListeners();
  }

  @visibleForTesting
  int? cachedFileRowsForTesting(int id) => _fileLocations[id]?.length;

  // A new reference could otherwise escape validation of the cached rows.
  // Bulk window replacement and login changes still clear the entire cache.
  void _fileChanged(TgMessage? before, TgMessage? after) {
    final oldId = before?.content.file?.id;
    final newId = after?.content.file?.id;
    if (oldId == newId) return;
    _fileIndex.change(before?.chatId ?? after!.chatId, oldId, newId);
    if (oldId != null) _fileLocations.remove(oldId);
    if (newId != null) _fileLocations.remove(newId);
  }

  // Validate every reference before applying progress to any of them.
  bool _locateFileRows(int id, List<_FileLocation> locations) {
    for (var i = 0; i < locations.length; i++) {
      final location = locations[i];
      final rows = _messages[location.chat];
      if (rows == null) return false;
      var index = location.index;
      if (index >= rows.length || rows[index].id != location.message) {
        index = _position(rows, location.message);
        if (index == rows.length || rows[index].id != location.message) {
          return false;
        }
        locations[i] = (
          chat: location.chat,
          index: index,
          message: location.message,
        );
      }
      if (rows[index].content.file?.id != id) return false;
    }
    return true;
  }

  bool _refreshFileRows(int id, TgFile next) {
    var changed = false;
    void refresh(List<TgMessage> rows, int index) {
      final message = rows[index];
      final pending = _historyTurns[message.chatId];
      if (pending != null && !pending.record(next)) {
        _historyTurns.remove(message.chatId);
      }
      final updated = message.withFileProgress(next);
      if (identical(message, updated)) return;
      rows[index] = updated;
      final chat = chats[message.chatId];
      if (identical(chat?.lastMessage, message)) chat!.lastMessage = updated;
      changed = true;
    }

    _fileRowsScanned = 0;
    final cached = _fileLocations[id];
    if (cached != null) {
      if (_locateFileRows(id, cached)) {
        for (final location in cached) {
          refresh(_messages[location.chat]!, location.index);
        }
        return changed;
      }
      _fileLocations.remove(id);
    }

    final locations = <_FileLocation>[];
    var overflow = false;
    final candidates = _fileIndex.lookup(id);
    final windows = candidates == null
        ? _messages.values
        : candidates.map((chat) => _messages[chat]).nonNulls;
    for (final rows in windows) {
      _fileRowsScanned += rows.length;
      for (var i = 0; i < rows.length; i++) {
        final row = rows[i];
        if (row.content.file?.id != id) continue;
        refresh(rows, i);
        if (locations.length < _locationsPerFile) {
          locations.add((chat: row.chatId, index: i, message: row.id));
        } else {
          overflow = true;
        }
      }
    }
    // Never use a partial index. An eviction only costs a fresh scan.
    if (overflow) return changed;
    if (_fileLocations.length >= _trackedFiles) {
      _fileLocations.remove(_fileLocations.keys.first);
    }
    _fileLocations[id] = locations;
    return changed;
  }

  // Chats.

  /// False keeps automatic read-through disabled for this open turn. A
  /// partially valid page can still supply independently valid display rows.
  Future<bool> openChat(
    int chatId, {
    bool Function()? stillCurrent,
    bool captureUnread = false,
    bool refreshLatest = false,
    void Function()? onOpened,
  }) async {
    final generation = _startupGeneration;
    final actor = selfUserId;
    final chat = chats[chatId];
    bool current() =>
        (stillCurrent?.call() ?? true) &&
        _startupCurrent(generation) &&
        bridgeLogin != null &&
        selfUserId == actor &&
        identical(chat, chats[chatId]);

    if (chat == null || !current()) return false;
    await engine.send({'@type': 'openChat', 'chat_id': chatId});
    if (!current()) return false;
    onOpened?.call();
    return loadOpeningPage(
      chatId,
      stillCurrent: current,
      captureUnread: captureUnread,
      refreshLatest: refreshLatest,
    );
  }

  /// Retry a failed history fetch without reopening a chat TDLib already
  /// accepted. A live row during the outage does not fill the missing page.
  Future<bool> loadOpeningPage(
    int chatId, {
    required bool Function() stillCurrent,
    required bool captureUnread,
    bool refreshLatest = true,
  }) async {
    final actor = selfUserId;
    final chat = chats[chatId];
    if (!stillCurrent() || bridgeLogin == null || chat == null) {
      return false;
    }
    final marker = chat.currentInboxMarker;
    if (captureUnread && chat.unread > 0 && marker != null && marker > 0) {
      return _captureUnread(chat, actor, marker, stillCurrent);
    } else if (_needsLatest(chatId) ||
        (refreshLatest && _messages[chatId]?.isNotEmpty == true)) {
      return _loadOlder(chatId, 50, stillCurrent, latest: true);
    } else if ((_messages[chatId] ?? const []).isEmpty) {
      return _loadOlder(chatId, 50, stillCurrent);
    }
    return true;
  }

  Future<bool> _captureUnread(
    TgChat chat,
    int actor,
    int marker,
    bool Function() stillCurrent,
  ) async {
    const limit = 50;
    final id = chat.id;
    final generation = _startupGeneration;
    final turn = _TelegramHistoryPage();
    _historyTurns[id] = turn;
    _unreadAnchors.remove(id);

    bool current() =>
        stillCurrent() &&
        _startupCurrent(generation) &&
        bridgeLogin != null &&
        identical(_historyTurns[id], turn) &&
        selfUserId == actor &&
        identical(chats[id], chat) &&
        chat.currentInboxMarker == marker &&
        chat.unread > 0;

    try {
      if (!current()) return false;
      final answer = await engine.send({
        '@type': 'getChatHistory',
        'chat_id': id,
        'from_message_id': 0,
        'offset': 0,
        'limit': limit,
        'only_local': false,
      });
      if (!current()) return false;
      final page = answer['messages'];
      if (answer['@type'] != 'messages' ||
          page is! List ||
          page.isEmpty ||
          page.length > limit) {
        return false;
      }
      final rows = <TgMessage>[for (final json in page) ?_historyRow(json, id)];
      if (rows.isEmpty || !current() || !_matchesProgress(id, rows)) {
        return false;
      }
      var plan = rows.length == page.length
          ? TelegramUnread.plan(marker, rows)
          : TelegramUnread.invalid;

      List<TgMessage>? olderRows;
      if (plan == TelegramUnread.older) {
        // Show the latest history while TDLib looks for the unread boundary.
        // A failed or outdated continuation never takes this page away.
        _mergeHistoryPage(chat, rows, valid: true, latest: true);
        notifyListeners();
        if (!current() || _needsLatest(id)) return false;
        olderRows = await _olderUnreadRows(id, rows.last.id, limit, current);
        if (!current() || olderRows == null) return false;
        rows.addAll(olderRows);
        plan = TelegramUnread.plan(marker, rows);
        if (!plan.foundMarker) return false;
      }

      _mergeHistoryPage(
        chat,
        olderRows ?? rows,
        valid: plan != TelegramUnread.invalid,
        latest: olderRows == null,
      );
      final index = plan.index;
      if (index != null && !_needsLatest(id)) {
        final candidate = rows[index];
        if (candidate.content.kind != TgContentKind.deleted &&
            visibleMessage(id, candidate.id) != null) {
          _unreadAnchors[id] = (
            chat: chat,
            actor: actor,
            marker: marker,
            id: candidate.id,
          );
        }
      }
      notifyListeners();
      return current() && firstUnreadAnchor(id) != null;
    } finally {
      if (identical(_historyTurns[id], turn)) {
        _historyTurns.remove(id);
      }
    }
  }

  Future<List<TgMessage>?> _olderUnreadRows(
    int chatId,
    int cursor,
    int limit,
    bool Function() current,
  ) async {
    final Map<String, dynamic> answer;
    try {
      answer = await engine.send({
        '@type': 'getChatHistory',
        'chat_id': chatId,
        'from_message_id': cursor,
        'offset': 0,
        // Leave room for TDLib to repeat the cursor at the start of the page.
        'limit': limit + 1,
        'only_local': false,
      });
    } catch (_) {
      return null;
    }
    if (!current()) return null;
    final page = answer['messages'];
    if (answer['@type'] != 'messages' ||
        page is! List ||
        page.length > limit + 1) {
      return null;
    }
    final rows = <TgMessage>[];
    for (final raw in page) {
      final row = _historyRow(raw, chatId);
      if (row == null) return null;
      rows.add(row);
    }
    final accepted = TelegramPolicy.cursor(cursor, rows);
    if (accepted == null || !current() || !_matchesProgress(chatId, rows)) {
      return null;
    }
    if (accepted.skip) rows.removeAt(0);
    if (rows.length > limit) rows.removeLast();
    return rows;
  }

  Future<void> closeChat(int chatId) async {
    if (bridgeLogin == null) return;
    try {
      await engine.send({'@type': 'closeChat', 'chat_id': chatId});
    } on TdError {
      // Already gone.
    }
  }

  TgMessage? _historyRow(Object? json, int chatId) {
    if (json is! Map ||
        json['scheduling_state'] != null ||
        json['@type'] != 'message' ||
        json['is_outgoing'] is! bool ||
        json['content'] is! Map ||
        tdDecimalInt(json['chat_id']) != chatId ||
        (tdDecimalInt(json['id']) ?? 0) <= 0) {
      return null;
    }
    for (final field in const ['date', 'edit_date']) {
      if (field == 'edit_date' && json[field] == null) continue;
      final seconds = tdDecimalInt(json[field]);
      if (seconds == null ||
          seconds < -8640000000000 ||
          seconds > 8640000000000) {
        return null;
      }
    }
    final row = TgMessage.parse(json);
    if (row != null) _withdrawRestricted(row);
    return row;
  }

  // A transfer can occur in several messages with different captions and
  // names. An overlapping copy of the *same* message must still describe
  // the file that received progress while the request was outstanding.
  bool _matchesProgress(int id, List<TgMessage?> page) {
    final transfers = _historyTurns[id]?.files;
    if (transfers == null || transfers.isEmpty) return true;
    final cached = _messages[id];
    if (cached == null || cached.isEmpty) return true;
    for (final row in page) {
      if (row == null || row.id < cached.first.id || row.id > cached.last.id) {
        continue;
      }
      final index = _position(cached, row.id);
      if (index >= cached.length || cached[index].id != row.id) continue;
      final prior = cached[index];
      final file = prior.content.file;
      final fresh = row.content.file;
      if (!transfers.containsKey(file?.id) &&
          !transfers.containsKey(fresh?.id)) {
        continue;
      }
      if (file == null ||
          fresh == null ||
          file.id != fresh.id ||
          file.name != fresh.name ||
          file.size > 0 && fresh.size > 0 && file.size != fresh.size ||
          prior.senderId != row.senderId ||
          prior.outgoing != row.outgoing ||
          prior.editedAt != row.editedAt ||
          prior.canBeSaved != row.canBeSaved ||
          prior.content.kind != row.content.kind ||
          prior.content.mediaSpoiler != row.content.mediaSpoiler ||
          !prior.content.sameText(row.content)) {
        return false;
      }
    }
    return true;
  }

  void _mergeHistoryPage(
    TgChat chat,
    List<TgMessage?> rows, {
    required bool valid,
    required bool latest,
    TelegramSelection? selection,
  }) {
    final id = chat.id;
    // Publish a single non-live history batch. Do not relay any rows or
    // let observers act on a partial page. Keep the same newest-first cap.
    final cached = _messages[id] ?? const <TgMessage>[];
    final plan =
        selection ??
        TelegramPolicy.history([
          for (final row in cached) row.id,
          for (final row in rows) row!.id,
        ]);
    final files = _historyTurns[id]!.files;
    TgMessage materialize(int at) {
      if (at < cached.length) return cached[at];
      final row = rows[at - cached.length]!;
      final progress = files[row.content.file?.id];
      return progress == null ? row : row.withFileProgress(progress);
    }

    final merged = [for (final at in plan.positions) materialize(at)];
    if (plan.more) _fullyLoaded.remove(id);
    _fileLocations.clear();
    // A stale opening page can contain a perfectly valid unread marker
    // while omitting the known latest row. Keep its useful display rows,
    // but do not use that page as proof of the current unread window.
    final hasTail =
        plan.positions.last == cached.length &&
        (_pendingPreview[id] ?? 0) <= merged.last.id;
    if (latest && valid && hasTail) _pendingPreview.remove(id);
    if (!valid || (latest ? !hasTail : _needsLatest(id))) {
      _partialHistory[merged] = true;
    }
    _fileIndex.replace(id, merged);
    _messages[id] = merged;
    if (plan.positions.last >= cached.length &&
        merged.last.id >= (chat.lastMessage?.id ?? 0)) {
      chat.lastMessage = merged.last;
    }
  }

  /// Loads a page of history before the oldest message shown.
  Future<void> loadOlder(
    int chatId, {
    int limit = 50,
    bool Function()? stillCurrent,
  }) async {
    await _loadOlder(chatId, limit, stillCurrent);
  }

  Future<bool> _loadOlder(
    int chatId,
    int limit,
    bool Function()? stillCurrent, {
    bool latest = false,
  }) async {
    final generation = _startupGeneration;
    final actor = selfUserId;
    final chat = chats[chatId];
    if (chat == null || bridgeLogin == null) return false;
    bool current() =>
        (stillCurrent?.call() ?? true) &&
        _startupCurrent(generation) &&
        bridgeLogin != null &&
        selfUserId == actor &&
        identical(chat, chats[chatId]);

    if (!current()) return false;
    if (!latest && _fullyLoaded.contains(chatId)) return !_needsLatest(chatId);
    final oldest = latest ? 0 : _messages[chatId]?.firstOrNull?.id ?? 0;
    final requested = limit.clamp(1, 100);
    final turn = _TelegramHistoryPage();
    _historyTurns[chatId] = turn;
    try {
      final answer = await engine.send({
        '@type': 'getChatHistory',
        'chat_id': chatId,
        'from_message_id': oldest,
        'offset': 0,
        'limit': requested,
        'only_local': false,
      });
      if (!current() || !identical(_historyTurns[chatId], turn)) return false;
      final page = answer['messages'];
      if (answer['@type'] != 'messages' ||
          page is! List ||
          page.length > requested) {
        return false;
      }
      final rows = [for (final raw in page) _historyRow(raw, chatId)];
      if (!current() ||
          !identical(_historyTurns[chatId], turn) ||
          !_matchesProgress(chatId, rows)) {
        return false;
      }
      final cached = _messages[chatId] ?? const <TgMessage>[];
      final plan = TelegramPolicy.historyPage(
        [
          for (final row in cached) row.id,
          for (final row in rows) row?.id ?? 0,
        ],
        cached: cached.length,
        requested: requested,
        refresh: latest,
      );
      if (plan == null) return false;
      if (plan.window.positions.isEmpty) {
        _fullyLoaded.add(chatId);
        return !_needsLatest(chatId);
      }
      _unreadAnchors.remove(chatId);
      _mergeHistoryPage(
        chat,
        rows,
        valid: plan.valid,
        latest: oldest == 0,
        selection: plan.window,
      );
      notifyListeners();
      return current() &&
          identical(_historyTurns[chatId], turn) &&
          !_needsLatest(chatId);
    } finally {
      if (identical(_historyTurns[chatId], turn)) _historyTurns.remove(chatId);
    }
  }

  /// Look up one visible target without filtering the entire history per reply.
  TgMessage? visibleMessage(int chatId, int id) {
    if (bridgeLogin == null) return null;
    final rows = _messages[chatId];
    if (rows == null) return null;
    final index = historyIndexOf(rows, id);
    if (index < 0) return null;
    final row = rows[index];
    return mods.hidden(row) ? null : row;
  }

  /// Keep reactions and other metadata updates from invalidating a draft.
  /// Only a still-visible row with the original content can be targeted.
  bool hasCurrentTarget(TgMessage target) {
    final current = visibleMessage(target.chatId, target.id);
    return current != null &&
        current.senderId == target.senderId &&
        current.outgoing == target.outgoing &&
        current.editedAt == target.editedAt &&
        identical(current.content.revision, target.content.revision) &&
        current.content.kind != TgContentKind.deleted;
  }

  /// Only the last confirmed row of the current login can advance a
  /// receipt. A newer preview may be waiting for its live or history row.
  TgMessage? readTarget(int chatId) {
    if (bridgeLogin == null || _needsLatest(chatId)) return null;
    final chat = chats[chatId];
    final newest = _messages[chatId]?.lastOrNull;
    if (chat == null ||
        newest == null ||
        newest.chatId != chatId ||
        newest.id <= 0 ||
        newest.scheduled ||
        newest.sendState != TgSendState.sent ||
        newest.content.kind == TgContentKind.deleted ||
        (_pendingPreview[chatId] ?? 0) > newest.id ||
        mods.hidden(newest)) {
      return null;
    }
    return newest;
  }

  /// Tells Telegram the user read [chatId] up to now. This sends a read
  /// receipt: Telegram offers no way to read without one.
  Future<void> markRead(int chatId) async {
    final newest = readTarget(chatId);
    if (newest == null) return;
    await engine.send({
      '@type': 'viewMessages',
      'chat_id': chatId,
      'message_ids': [newest.id],
      'source': {'@type': 'messageSourceChatHistory'},
      'force_read': true,
    });
  }

  // Sending.

  // TDLib can deliver a final update before the sendMessage reply. Match
  // both the local message ID and this exact draft before clearing anything.
  void _finishDraft(int chatId, int localId, {required bool failed}) {
    final draft = _drafts[chatId];
    if (draft == null) return;
    if (draft._submitting) {
      // A completion for another message in this chat can also arrive
      // before TDLib replies. Match by ID once the local ID is known.
      final results = draft._earlyResults ??= <int, bool>{};
      if (results.length == 64 && !results.containsKey(localId)) {
        results.remove(results.keys.first);
      }
      results[localId] = failed;
      return;
    }
    if (draft._pendingId != localId) return;
    if (failed) {
      draft._pendingId = null;
      draft._failedId = localId;
      _draftChanges.add(chatId);
    } else {
      _drafts.remove(chatId);
    }
  }

  Future<bool> _sendMessage(
    int chatId,
    TelegramDraft? draft,
    Map<String, Object?> request,
  ) async {
    if (draft != null) {
      if (!identical(draft, draftOf(chatId)) || draft._submitting) return false;
      draft._attempted = true;
      draft._submitting = true;
    }
    try {
      final response = await engine.send(request);
      final Map result;
      if (request['@type'] == 'resendMessages') {
        final rows = response['messages'];
        final row = rows is List ? rows.singleOrNull : null;
        if (response['@type'] != 'messages' || row is! Map) {
          throw StateError('Unexpected Telegram retry result.');
        }
        result = row;
      } else {
        result = response;
      }
      final delivery = TelegramDelivery.check(
        chatId,
        result,
        earlyFailures: draft?._earlyResults,
      );
      if (delivery == TelegramDelivery.invalid) {
        throw StateError('Unexpected Telegram send result.');
      }
      if (delivery == TelegramDelivery.failed) {
        final localId = tdDecimalInt(result['id']);
        draft?._failedId = localId;
        // A pending send can fail before TDLib replies. It was admitted:
        // the failed row and retained draft already show the outcome, just
        // as if the same update arrived immediately after this reply.
        final state = result['sending_state'];
        if (draft != null &&
            draft._earlyResults?[localId] == true &&
            state is Map &&
            state['@type'] == 'messageSendingStatePending') {
          return true;
        }
        throw StateError('Telegram could not send the message.');
      }
      if (draft == null || !identical(_drafts[chatId], draft)) return true;
      if (delivery == TelegramDelivery.pending) {
        // Keep only this submission until its matching final update.
        draft._pendingId = tdDecimalInt(result['id']);
      } else {
        _drafts.remove(chatId);
      }
      _draftChanges.add(chatId);
      return true;
    } finally {
      draft?._submitting = false;
      draft?._earlyResults = null;
    }
  }

  TelegramBridgeLogin _requireLogin() {
    final current = bridgeLogin;
    if (current == null) throw StateError('Telegram is not signed in.');
    return current;
  }

  /// Sends [text]. [silent] sends without a notification sound; [sendAt]
  /// schedules it. Mod filters and commands apply first; a message a plugin
  /// blocks is not sent (returns false). A superseded or duplicate composer
  /// submission also returns false without sending.
  Future<bool> sendText(
    int chatId,
    String text, {
    int? replyTo,
    bool silent = false,
    DateTime? sendAt,
    TelegramDraft? draft,
  }) async {
    _requireLogin();
    if (chats[chatId]?.canPost != true) {
      throw StateError('Telegram posting unavailable.');
    }
    final out = _outgoing(chats[chatId]!, text);
    if (out == null) return false;
    if (out.length > 4096) {
      throw ArgumentError('Telegram messages are at most 4096 characters.');
    }
    return _sendMessage(chatId, draft, {
      '@type': 'sendMessage',
      'chat_id': chatId,
      if (replyTo != null)
        'reply_to': {
          '@type': 'inputMessageReplyToMessage',
          'message_id': replyTo,
        },
      'options': _sendOptions(silent, sendAt),
      'input_message_content': {
        '@type': 'inputMessageText',
        'text': {'@type': 'formattedText', 'text': out},
      },
    });
  }

  Map<String, Object?> _sendOptions(bool silent, DateTime? sendAt) => {
    '@type': 'messageSendOptions',
    'disable_notification': silent,
    if (sendAt != null)
      'scheduling_state': {
        '@type': 'messageSchedulingStateSendAtDate',
        'send_date': sendAt.toUtc().millisecondsSinceEpoch ~/ 1000,
        'repeat_period': 0,
      },
  };

  /// A voice note uses a separate preview. Never consume a typed draft
  /// or attach its text without asking the user.
  Future<TelegramDelivery> sendVoice(
    TgChat chat,
    VoiceRecordingResult recording, {
    TgMessage? reply,
    required bool Function() stillCurrent,
  }) {
    final login = _requireLogin();
    return _uploads.send(
      chatId: chat.id,
      recording: recording,
      replyTo: reply?.id,
      current: () =>
          identical(login, bridgeLogin) &&
          identical(chat, chats[chat.id]) &&
          chat.permits(TgContentKind.voice) &&
          (reply == null ||
              (reply.chatId == chat.id && hasCurrentTarget(reply))) &&
          stillCurrent(),
    );
  }

  String? _outgoing(TgChat chat, String text) =>
      mods.outgoing(text, botChat: botUsers.contains(chat.userId));

  /// Apply the same rules as a new text message before opening a file picker
  /// or requesting edit permission. An empty caption sends only the media
  /// or removes an existing caption.
  String filteredEditOrCaption(TgChat chat, String text) {
    if (text.isEmpty || mods.plugins.isEmpty) return text;
    final outgoing = _outgoing(chat, text);
    if (outgoing == null || (outgoing != text && outgoing.length > 4096)) {
      throw TelegramFilterBlocked();
    }
    return outgoing;
  }

  Future<void> sendFile(
    int chatId,
    String path, {
    String caption = '',
    String? reviewedCaption,
    int? replyTo,
    bool silent = false,
    TelegramDraft? draft,
    String? generatedName,
    bool Function()? stillCurrent,
    ({int width, int height})? photo,
    TelegramVideo? video,
  }) async {
    final login = _requireLogin();
    final chat = chats[chatId];
    if (path.trim().isEmpty ||
        (video != null && (!video.matches(path) || photo != null)) ||
        (photo != null &&
            (photo.width <= 0 ||
                photo.height <= 0 ||
                photo.width > 10000 ||
                photo.height > 10000))) {
      throw ArgumentError('Invalid Telegram attachment.');
    }
    final kind = video != null
        ? TgContentKind.video
        : photo != null
        ? TgContentKind.photo
        : TgContentKind.document;
    if (chat == null) throw StateError('Telegram target changed.');
    final outgoing = filteredEditOrCaption(chat, caption);
    if (reviewedCaption != null && reviewedCaption != outgoing) {
      throw TelegramFilterBlocked();
    }
    bool permitted() =>
        identical(login, bridgeLogin) &&
        identical(chat, chats[chatId]) &&
        chat.permits(kind);
    Future<void> submit(Map<String, Object?> local) async {
      if (!permitted() || !(stillCurrent?.call() ?? true)) {
        throw StateError('Telegram target changed.');
      }
      if (filteredEditOrCaption(chat, caption) != outgoing) {
        throw TelegramFilterBlocked();
      }
      final accepted = await _sendMessage(chatId, draft, {
        '@type': 'sendMessage',
        'chat_id': chatId,
        if (replyTo != null)
          'reply_to': {
            '@type': 'inputMessageReplyToMessage',
            'message_id': replyTo,
          },
        'options': _sendOptions(silent, null),
        'input_message_content': {
          if (video != null) ...{
            '@type': 'inputMessageVideo',
            'video': {
              '@type': 'inputVideo',
              'video': local,
              'start_timestamp': 0,
              'added_sticker_file_ids': const <int>[],
              'duration': video.seconds,
              'width': video.width,
              'height': video.height,
              'supports_streaming': video.streamable,
            },
            'show_caption_above_media': false,
            'has_spoiler': false,
          } else if (photo == null) ...{
            '@type': 'inputMessageDocument',
            'document': {
              '@type': 'inputDocument',
              'document': local,
              'disable_content_type_detection': true,
            },
          } else ...{
            ..._photoInput(local, photo.width, photo.height),
          },
          'caption': {'@type': 'formattedText', 'text': outgoing},
        },
      });
      if (!accepted) throw StateError('Telegram draft changed.');
    }

    if (generatedName == null) {
      return submit({'@type': 'inputFileLocal', 'path': path});
    }
    return _uploads.attachment(
      chatId: chatId,
      path: path,
      name: generatedName,
      current: permitted,
      submit: submit,
    );
  }

  // Retry, editing, deletion and saved pins compete for the same message. The
  // permission belongs to this one change on the original login and row.
  Future<void> _changeRemote(
    TgChat chat,
    TgMessage message, {
    required _MessageChange change,
    required bool Function() current,
    required Future<void> Function() submit,
  }) async {
    final login = _requireLogin();
    final title = chat.title;
    bool valid() =>
        identical(bridgeLogin, login) &&
        identical(chats[chat.id], chat) &&
        chat.title == title &&
        current();
    final key = (login, chat.id, message.id);
    if (!valid() || !_changing.add(key)) {
      throw StateError('Telegram message changed.');
    }
    try {
      // TDLib has no can_be_unpinned property. For the user's own Saved
      // Messages, verify the exact pin still exists before removing it.
      final unpin = change == _MessageChange.unpin;
      final result = await engine.send({
        '@type': unpin ? 'getMessage' : 'getMessageProperties',
        'chat_id': chat.id,
        'message_id': message.id,
      });
      if (!valid() ||
          result['@type'] != (unpin ? 'message' : 'messageProperties') ||
          result[change.field] != true ||
          (unpin &&
              (tdDecimalInt(result['id']) != message.id ||
                  tdDecimalInt(result['chat_id']) != chat.id))) {
        throw StateError('Telegram action unavailable.');
      }
      if (change == _MessageChange.discard) {
        final fresh = await engine.send({
          '@type': 'getMessage',
          'chat_id': chat.id,
          'message_id': message.id,
        });
        if (!valid() || !TelegramRetryPolicy.sameFailedRow(message, fresh)) {
          throw StateError('Telegram message changed.');
        }
      }
      await submit();
    } finally {
      _changing.remove(key);
    }
  }

  bool _savedChat(TgChat? chat) =>
      bridgeLogin != null &&
      chat != null &&
      chat.kind == TgChatKind.saved &&
      chat.id == selfUserId &&
      chat.userId == selfUserId;

  bool canChangeSavedPin(TgMessage row) {
    final chat = chats[row.chatId];
    if (chat == null || !_savedChat(chat) || row.isPinned == null) return false;
    final current = visibleMessage(row.chatId, row.id);
    return current != null &&
        current.isPinned == row.isPinned &&
        TelegramMessageContext.available(chat, current) &&
        hasCurrentTarget(row);
  }

  Future<void> changeSavedPin(
    TgMessage row, {
    required bool Function() stillCurrent,
  }) async {
    if (!canChangeSavedPin(row)) {
      throw StateError('Telegram pin unavailable.');
    }
    final pin = !row.isPinned!;
    await _changeRemote(
      chats[row.chatId]!,
      row,
      change: pin ? _MessageChange.pin : _MessageChange.unpin,
      current: () => canChangeSavedPin(row) && stillCurrent(),
      submit: () async {
        final result = await engine.send({
          '@type': pin ? 'pinChatMessage' : 'unpinChatMessage',
          'chat_id': row.chatId,
          'message_id': row.id,
          if (pin) 'only_for_self': true,
          if (pin) 'disable_notification': true,
        });
        if (result['@type'] != 'ok') {
          throw StateError('Telegram pin failed.');
        }
      },
    );
  }

  Future<void> edit(
    int chatId,
    int messageId,
    String text, {
    TelegramSpoilerEdit? spoilerEdit,
    bool Function()? stillCurrent,
  }) async {
    final chat = chats[chatId];
    final message = visibleMessage(chatId, messageId);
    if (chat == null ||
        message == null ||
        !chat.supportsEdit(message) ||
        !identical(message.content.spoilers, spoilerEdit?.source) ||
        spoilerEdit != null && spoilerEdit.text != text) {
      throw StateError('Telegram edit unavailable.');
    }
    final caption = message.content.supportsCaption;
    if ((!caption && text.trim().isEmpty) || text.length > 4096) {
      throw ArgumentError('Invalid Telegram edit length.');
    }
    final outgoing = filteredEditOrCaption(chat, text);
    // Applying a replacement to the raw text would expose spoiler ranges
    // or move their boundaries. Only an unchanged formatted edit is safe.
    if (spoilerEdit != null && outgoing != text) throw TelegramFilterBlocked();
    await _changeRemote(
      chat,
      message,
      change: _MessageChange.edit,
      current: () =>
          chat.supportsEdit(message) &&
          hasCurrentTarget(message) &&
          (stillCurrent?.call() ?? true),
      submit: () async {
        if (filteredEditOrCaption(chat, text) != outgoing) {
          throw TelegramFilterBlocked();
        }
        final formatted =
            spoilerEdit?.formatted ??
            {'@type': 'formattedText', 'text': outgoing};
        final result = await engine.send({
          '@type': caption ? 'editMessageCaption' : 'editMessageText',
          'chat_id': chatId,
          'message_id': messageId,
          if (caption) ...{
            'caption': formatted,
            'show_caption_above_media': message.content.captionAboveMedia,
          } else
            'input_message_content': {
              '@type': 'inputMessageText',
              'text': formatted,
              if (spoilerEdit != null)
                'link_preview_options': TelegramSpoilers.noPreview,
            },
        });
        final updated = TgMessage.parse(result);
        if (TelegramDelivery.check(chatId, result) != TelegramDelivery.sent ||
            tdDecimalInt(result['id']) != message.id ||
            updated == null ||
            updated.senderId != message.senderId ||
            updated.scheduled ||
            updated.content.kind != message.content.kind ||
            updated.content.originalText != outgoing ||
            !(spoilerEdit?.updated?.same(updated.content.spoilers) ??
                updated.content.spoilers == null)) {
          throw StateError('Unexpected Telegram edit result.');
        }
      },
    );
  }

  Future<void> delete(
    int chatId,
    int messageId, {
    required bool forEveryone,
    bool Function()? stillCurrent,
  }) async {
    final chat = chats[chatId];
    final preview = !_messages.containsKey(chatId);
    final row = preview ? chat?.lastMessage : visibleMessage(chatId, messageId);
    if (chat == null ||
        row == null ||
        row.id != messageId ||
        !chat.supportsDeletion(row, forEveryone: forEveryone)) {
      throw StateError('Telegram deletion unavailable.');
    }
    await _changeRemote(
      chat,
      row,
      change: forEveryone
          ? _MessageChange.deleteForAll
          : _MessageChange.deleteForMe,
      current: () =>
          (preview
              ? !_messages.containsKey(chatId) &&
                    identical(chat.lastMessage, row) &&
                    !mods.hidden(row)
              : hasCurrentTarget(row)) &&
          (stillCurrent?.call() ?? true),
      submit: () => _deleteMessage(row, forEveryone: forEveryone),
    );
  }

  Future<void> _deleteMessage(
    TgMessage row, {
    required bool forEveryone,
  }) async {
    final result = await engine.send({
      '@type': 'deleteMessages',
      'chat_id': row.chatId,
      'message_ids': [row.id],
      'revoke': forEveryone,
    });
    if (result['@type'] != 'ok') {
      throw StateError('Telegram deletion failed.');
    }
  }

  final _reactionVersion = Expando<Object>();
  Object _emojiVersion = Object();

  /// Resolve only on a reaction action. Opening a message menu, copying
  /// content and replying never require this extra TDLib request.
  Future<TelegramReactionMenu> reactionsFor(
    TgMessage target, {
    required bool Function() stillCurrent,
  }) async {
    final login = _requireLogin();
    final chat = chats[target.chatId];
    if (chat == null ||
        target.id <= 0 ||
        target.scheduled ||
        target.selfDestruct ||
        target.sendState != TgSendState.sent ||
        !hasCurrentTarget(target)) {
      throw StateError('Telegram message changed.');
    }
    final version = _reactionVersion[chat];
    final emoji = _emojiVersion;
    final permitted = chat.canReact;
    bool valid() =>
        identical(login, bridgeLogin) &&
        identical(chat, chats[target.chatId]) &&
        identical(version, _reactionVersion[chat]) &&
        identical(emoji, _emojiVersion) &&
        permitted == chat.canReact &&
        hasCurrentTarget(target) &&
        identical(
          target.myReactions,
          visibleMessage(chat.id, target.id)?.myReactions,
        );
    if (!stillCurrent() || !valid()) {
      throw StateError('Telegram message changed.');
    }
    final options = permitted
        ? await engine.send({
            '@type': 'getMessageAvailableReactions',
            'chat_id': chat.id,
            'message_id': target.id,
            'row_size': 6,
          })
        : null;
    if (!stillCurrent() || !valid()) {
      throw StateError('Telegram message changed.');
    }
    return TelegramReactionMenu._(
      target,
      TelegramReactions.project(target.myReactions, options),
      valid,
    );
  }

  Future<void> react(
    int chatId,
    int messageId,
    String emoji, {
    TgMessage? expected,
    TelegramReactionMenu? menu,
    bool Function()? stillCurrent,
  }) async {
    final login = _requireLogin();
    final message = expected ?? visibleMessage(chatId, messageId);
    bool active() =>
        identical(login, bridgeLogin) && (stillCurrent?.call() ?? true);
    if (message == null ||
        message.chatId != chatId ||
        message.id != messageId ||
        message.scheduled ||
        message.selfDestruct ||
        message.sendState != TgSendState.sent ||
        !TelegramReactions.valid(emoji) ||
        !active() ||
        !hasCurrentTarget(message)) {
      throw StateError('Telegram message changed.');
    }
    final mine = message.myReactions.contains(emoji);
    final choices =
        menu ??
        (mine ? null : await reactionsFor(message, stillCurrent: active));
    if (!active() ||
        !hasCurrentTarget(message) ||
        !identical(
          message.myReactions,
          visibleMessage(chatId, messageId)?.myReactions,
        ) ||
        (!mine && chats[chatId]?.canReact != true) ||
        (choices != null && !choices._consume(message, emoji))) {
      throw StateError('Telegram reactions unavailable.');
    }
    final response = await engine.send({
      '@type': mine ? 'removeMessageReaction' : 'addMessageReaction',
      'chat_id': chatId,
      'message_id': messageId,
      'reaction_type': {'@type': 'reactionTypeEmoji', 'emoji': emoji},
      if (!mine) 'is_big': false,
      if (!mine) 'update_recent_reactions': false,
    });
    if (response['@type'] != 'ok') {
      throw StateError('Telegram reaction failed.');
    }
  }

  // Files.

  /// Acknowledge actual presentation, never a download or a hidden page.
  Future<void> photoOpened(TgMessage target) =>
      _opened(target, TgContentKind.photo);

  Future<void> videoOpened(TgMessage target) =>
      target.content.kind == TgContentKind.videoNote
      ? _noteOpened(target, TgContentKind.videoNote)
      : _opened(target, TgContentKind.video);

  Future<void> audioListened(TgMessage target) =>
      _opened(target, TgContentKind.audio);

  Future<void> voiceListened(TgMessage target) =>
      _noteOpened(target, TgContentKind.voice);

  Future<void> _noteOpened(TgMessage target, TgContentKind kind) async {
    if (target.outgoing ||
        target.content.noteOpened != false ||
        visibleMessage(target.chatId, target.id)?.content.noteOpened != false) {
      return;
    }
    await _opened(target, kind);
  }

  Future<void> _opened(TgMessage target, TgContentKind kind) async {
    if (target.content.kind != kind ||
        target.content.secret ||
        target.selfDestruct ||
        target.scheduled ||
        target.sendState != TgSendState.sent ||
        target.id <= 0 ||
        target.content.file?.path == null ||
        !hasCurrentTarget(target) ||
        visibleMessage(target.chatId, target.id)?.content.file?.path !=
            target.content.file?.path) {
      return;
    }
    await _acknowledgePresentation(target);
  }

  Future<void> _acknowledgePresentation(TgMessage target) async {
    try {
      await engine.send({
        '@type': 'openMessageContent',
        'chat_id': target.chatId,
        'message_id': target.id,
      });
    } on Exception {
      // A best-effort receipt must never be replayed after an account switch.
    }
  }

  Future<void> download(TgFile file) async {
    if (_transfers.busy(file.id)) return;
    await _downloadFile(file, limit: 0);
  }

  Future<Map<String, dynamic>> _downloadFile(
    TgFile file, {
    required int limit,
  }) async {
    _requireLogin();
    final request = _transfers.begin(file);
    Map<String, dynamic>? answer;
    try {
      answer = await engine.send({
        '@type': 'downloadFile',
        'file_id': file.id,
        'priority': 1,
        'offset': 0,
        'limit': limit,
        'synchronous': false,
      });
      return answer;
    } finally {
      if (_transfers.finish(request) &&
          answer != null &&
          answer['@type'] == 'file' &&
          tdDecimalInt(answer['id']) == file.id &&
          answer['local'] is Map) {
        _onFile(answer, initial: file);
      }
    }
  }

  // Only stop controls need to rebuild while a request is pending. The
  // transfer and its bytes continue to follow updateFile across routes.
  final _stopChanges = ValueNotifier<int>(0);
  Listenable get downloadStops => _stopChanges;
  bool stoppingDownload(int id) => _transfers.stopping(id);

  Future<void> cancelDownload(TgFile file) async {
    final login = _requireLogin();
    final request = _transfers.beginStop(file);
    try {
      final reply = engine.send({
        '@type': 'cancelDownloadFile',
        'file_id': file.id,
        'only_if_pending': false,
      });
      if (identical(login, bridgeLogin)) _stopChanges.value++;
      if ((await reply)['@type'] != 'ok') {
        throw StateError('Telegram transfer unavailable.');
      }
    } finally {
      if (_transfers.finishStop(file.id, request) &&
          identical(login, bridgeLogin)) {
        _stopChanges.value++;
      }
    }
  }

  int get activeDownloadCount =>
      bridgeLogin == null ? 0 : _transfers.active.length;

  /// Files being downloaded now (the download manager).
  List<TgFile> get activeDownloads => bridgeLogin == null
      ? const []
      : _transfers.active.toList(growable: false);

  /// Never trust a cached transfer's name or local path. Use only a current,
  /// visible and unprotected document in the live history. The file index is
  /// deliberately small, so a miss falls back to the file ID without a scan.
  String? downloadName(TgFile transfer) {
    if (bridgeLogin == null || !identical(files[transfer.id], transfer)) {
      return null;
    }
    final location = _fileLocations[transfer.id]?.firstOrNull;
    if (location == null) return null;
    final chat = chats[location.chat];
    final rows = _messages[location.chat];
    if (chat == null || rows == null || location.index >= rows.length) {
      return null;
    }
    final row = rows[location.index];
    final file = row.content.file;
    if (file == null ||
        file.id != transfer.id ||
        row.id != location.message ||
        row.content.kind != TgContentKind.document ||
        row.content.mediaSpoiler ||
        !row.saveGranted ||
        !TelegramMessageContext.available(chat, row) ||
        !chat.access(row).external ||
        !TelegramDocument.historyName(file.name) ||
        mods.hidden(row)) {
      return null;
    }
    return file.name;
  }

  // Sponsored messages (required in channels) and tools.

  // A TDLib sponsor message ID is unique in its chat. Only the exact
  // chat and login that produced this object may report it.
  final _sponsorship = Expando<({TelegramBridgeLogin login, TgChat chat})>();
  final _shownSponsors = Expando<bool>();

  bool _sponsorChat(TgChat chat) =>
      chat.kind == TgChatKind.channel ||
      chat.kind == TgChatKind.private && botUsers.contains(chat.userId);

  bool currentSponsored(int chatId, TgSponsored ad) {
    final origin = _sponsorship[ad];
    if (origin == null ||
        !identical(origin.login, bridgeLogin) ||
        !identical(origin.chat, chats[chatId]) ||
        !_sponsorChat(origin.chat)) {
      return false;
    }
    final rows = _messages[chatId];
    if (rows == null) return true;
    final i = _position(rows, ad.id);
    return i == rows.length || rows[i].id != ad.id;
  }

  /// Accept only complete text placements until the sponsored media is
  /// fully available. Do not announce a partial caption as a viewed ad.
  Future<List<TgSponsored>> sponsoredFor(int chatId) async {
    final login = bridgeLogin;
    final chat = chats[chatId];
    if (login == null || chat == null || !_sponsorChat(chat)) {
      return const [];
    }
    try {
      final answer = await engine.send({
        '@type': 'getChatSponsoredMessages',
        'chat_id': chatId,
      });
      if (!identical(login, bridgeLogin) ||
          !identical(chat, chats[chatId]) ||
          answer['@type'] != 'sponsoredMessages') {
        return const [];
      }
      final result = <TgSponsored>[];
      final ids = <int>{};
      for (final raw in _list(answer['messages']).take(5)) {
        final ad = TgSponsored.parse(raw);
        if (ad == null || !ids.add(ad.id)) continue;
        _sponsorship[ad] = (login: login, chat: chat);
        if (currentSponsored(chatId, ad)) result.add(ad);
      }
      return result;
    } on TdError {
      return const [];
    }
  }

  /// Unlike a normal read receipt, a sponsored view cannot force a chat read.
  Future<void> sponsoredShown(int chatId, TgSponsored sponsored) async {
    if (!currentSponsored(chatId, sponsored) ||
        _shownSponsors[sponsored] == true) {
      return;
    }
    _shownSponsors[sponsored] = true;
    try {
      await engine.send({
        '@type': 'viewMessages',
        'chat_id': chatId,
        'message_ids': [sponsored.id],
        'source': {'@type': 'messageSourceChatHistory'},
        'force_read': false,
      });
    } on TdError {
      // Do not retry an uncertain impression.
    }
  }

  Future<void> sponsoredOpened(int chatId, TgSponsored sponsored) async {
    if (sponsored.url.isEmpty || !currentSponsored(chatId, sponsored)) return;
    try {
      await engine.send({
        '@type': 'clickChatSponsoredMessage',
        'chat_id': chatId,
        'message_id': sponsored.id,
        'is_media_click': false,
        'from_fullscreen': false,
      });
    } on TdError {
      // A failure to report cannot reopen the external link.
    }
  }

  /// Translates [text] with Telegram's own translation service.
  Future<String> translate(String text) async {
    final login = _requireLogin();
    final answer = await engine.send({
      '@type': 'translateText',
      'text': {'@type': 'formattedText', 'text': text},
      'to_language_code': mods.translateTo.isEmpty
          ? languageCode
          : mods.translateTo,
    });
    if (!identical(login, bridgeLogin)) {
      throw StateError('Telegram login changed.');
    }
    final translated = tdText(answer['text'], maxTelegramTextChars);
    return TelegramSpoilers.parse(translated, answer['entities'])?.masked ??
        translated;
  }

  /// The loaded history of [chatId] as JSON, for the user's own export.
  String exportChat(int chatId) {
    _requireLogin();
    final chat = chats[chatId];
    return const JsonEncoder.withIndent('  ').convert({
      'chat': chat?.title ?? '$chatId',
      'exportedFrom': 'Conest (unofficial Telegram client)',
      'messages': [
        for (final message in _messages[chatId] ?? const <TgMessage>[])
          if (chat?.access(message).copy == true && !mods.hidden(message))
            {
              'id': message.id,
              'date': message.date.toIso8601String(),
              'from': message.outgoing
                  ? selfName
                  : (nameOf(message.senderId).isEmpty
                        ? '${message.senderId}'
                        : nameOf(message.senderId)),
              'text': message.content.text,
              'type': message.content.kind.name,
            },
      ],
    });
  }

  @override
  void dispose() {
    _retireCodeRequest();
    _pausedDrafts = null;
    _memberDirectory?.close();
    _uploads.retire();
    _drafts.clear();
    _namesInView.clear();
    _privateByUser.clear();
    unawaited(_draftChanges.close());
    _resetListPages();
    _fileLocations.clear();
    _fileIndex.clear();
    _closed = true;
    _stopChanges.dispose();
    _earlier?.close();
    _historyTurns.clear();
    _unreadAnchors.clear();
    _subscription?.cancel();
    super.dispose();
  }
}

final class TelegramReactionMenu {
  TelegramReactionMenu._(this._message, this.options, this._valid);
  final TgMessage _message;
  final List<String> options;
  final bool Function() _valid;
  bool _used = false;
  bool get current => !_used && _valid();
  bool _consume(TgMessage target, String emoji) {
    if (!identical(target, _message) || !current || !options.contains(emoji)) {
      return false;
    }
    _used = true;
    return true;
  }
}

class _NoSenderName implements ValueListenable<String> {
  const _NoSenderName();
  @override
  String get value => '';
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}

class _SenderName extends ChangeNotifier implements ValueListenable<String> {
  _SenderName(this.client, this.login, this.id);
  final TelegramClient client;
  final TelegramBridgeLogin login;
  final int id;

  @override
  String get value =>
      identical(client.bridgeLogin, login) ? client.nameOf(id) : '';
  void changed() => notifyListeners();

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners && identical(client._namesInView[id], this)) {
      client._namesInView.remove(id);
    }
  }
}

enum TelegramHistoryFilter {
  pinned('searchMessagesFilterPinned'),
  mentions('searchMessagesFilterUnreadMention'),
  reactions('searchMessagesFilterUnreadReaction');

  const TelegramHistoryFilter(this._tdType);
  final String _tdType;

  bool _accepts(Object? item) {
    if (item is! Map || item['sending_state'] != null) return false;
    return switch (this) {
      pinned => item['is_pinned'] == true,
      mentions => item['contains_unread_mention'] == true,
      reactions =>
        item['unread_reactions'] is List &&
            (item['unread_reactions'] as List).isNotEmpty,
    };
  }
}

/// One read-only history page. The live chat remains the sole owner of its
/// message window and read state. Never publish older rows into that window.
class TelegramEarlierHistory {
  TelegramEarlierHistory._(
    this.client,
    this.chat,
    this._boundary, {
    this.searching = false,
    this.filter,
    _TelegramDiscussion? discussion,
  }) : _discussion = discussion,
       _actor = client.selfUserId,
       _before = _boundary;

  final TelegramClient client;
  final TgChat chat;
  final bool searching;
  final TelegramHistoryFilter? filter;
  final _TelegramDiscussion? _discussion;
  TelegramMessageContext? _context;
  bool get comments => _discussion != null;
  bool get showCommentComposer => _discussion?._ready == true && current;
  bool get canComposeComment =>
      _discussion?._ready == true &&
      current &&
      !_busy &&
      _discussion?._submitting == null &&
      _discussion?._uncertain == false;

  Future<TelegramCommentReply?> reviewComment(
    String input, {
    required bool Function() stillCurrent,
  }) => TelegramCommentReply._prepare(this, input, stillCurrent);

  void _checkSource() {
    if (!current) close();
  }

  final int _actor;
  int _boundary;
  int _before;
  List<TgMessage> _page = const [];
  // Keep only numeric cursors for recent search pages. Restore the live
  // window from local rows once those cursors run out. No earlier message
  // bodies or attachment paths are kept for navigation.
  late final _pages = ListQueue<({int before, int newest, int length})>();
  bool _busy = false;
  bool _stopped = false;
  VoidCallback? onRetired;

  bool get current =>
      identical(client._earlier, this) &&
      client.bridgeLogin != null &&
      client.selfUserId == _actor &&
      identical(client.chats[chat.id], chat) &&
      (_discussion?.valid(client, chat) ?? true);

  bool get canContinue =>
      current && !_busy && !_stopped && _discussion?._submitting == null;

  bool get showingOlderResults => searching && _pages.isNotEmpty;
  bool get canGoNewer => showingOlderResults && current && !_busy;

  void _showLoaded(List<TgMessage> loaded) {
    _pages.clear();
    _before = _boundary = loaded.first.id;
    _page = loaded.reversed.toList(growable: false);
    _stopped =
        _before <= 0 ||
        client.historyComplete(chat.id) ||
        !chat.supportsHistoryPages;
  }

  List<TgMessage> get visibleRows => [
    if (current)
      for (final row in _page)
        if (!client.mods.hidden(row)) row,
  ];

  /// Apply local filters before counting results. A replacement page,
  /// login, edit, deletion or a changed query cancels the scan. Yield in
  /// bounded chunks even if every message contains a long caption.
  Future<({List<TgMessage> rows, int total})?> search(
    String query, {
    TelegramSearchFilter filter = TelegramSearchFilter.all,
    required bool Function() stillCurrent,
  }) async {
    if (!searching || !current || query.length > 256) return null;
    final page = _page;
    bool valid() => identical(page, _page) && current && stillCurrent();
    if (!valid()) return null;
    final needle = query.trim().toLowerCase();
    final rows = <TgMessage>[];
    final pending = <TgMessage>[];
    var total = 0;
    var characters = 0;
    for (final (index, row) in page.indexed) {
      if (characters >= 65536 ||
          (index > 0 && index % TelegramSearch.chunk == 0)) {
        TelegramSearch.append(rows, pending, needle, filter);
        pending.clear();
        await Future<void>.delayed(Duration.zero);
        if (!valid()) return null;
        characters = 0;
      }
      final content = row.content;
      characters += content.originalText.length;
      if (row.id <= 0 ||
          row.scheduled ||
          row.sendState != TgSendState.sent ||
          content.kind == TgContentKind.deleted ||
          content.kind == TgContentKind.other ||
          client.mods.hidden(row)) {
        continue;
      }
      total++;
      pending.add(row);
    }
    TelegramSearch.append(rows, pending, needle, filter);
    return valid() ? (rows: rows, total: total) : null;
  }

  void close() {
    if (!identical(client._earlier, this)) return;
    client._earlier = null;
    if (searching) _pages.clear();
    _context?.close();
    if (comments) {
      client.removeListener(_checkSource);
      _discussion?._submitting?._finish(TelegramDelivery.invalid);
    }
    _page = const [];
    final notify = onRetired;
    onRetired = null;
    notify?.call();
  }

  // This includes edits and removals outside the latest-message cache.
  void _observe(Map<String, dynamic> update) {
    if (_discussion?.invalidated(chat, update) == true) {
      close();
      return;
    }
    switch (update['@type']) {
      case 'updateAuthorizationState':
        close();
      case 'updateChatHasProtectedContent':
        // Never allow an outstanding export to survive a protection
        // change, even if a second update immediately restores access.
        if (tdDecimalInt(update['chat_id']) == chat.id) {
          _context?._retireDocumentAccess();
        }
      case 'updateMessageIsPinned':
      case 'updateMessageMentionRead':
      case 'updateChatUnreadMentionCount':
      case 'updateMessageUnreadReactions':
      case 'updateChatUnreadReactionCount':
        final affected = switch (update['@type']) {
          'updateMessageIsPinned' => TelegramHistoryFilter.pinned,
          'updateMessageMentionRead' ||
          'updateChatUnreadMentionCount' => TelegramHistoryFilter.mentions,
          _ => TelegramHistoryFilter.reactions,
        };
        if (filter == affected && tdDecimalInt(update['chat_id']) == chat.id) {
          close();
        }
      case 'updateDeleteMessages':
      case 'updateMessageEdited':
      case 'updateMessageContent':
        if (tdInt(update['chat_id']) == chat.id) close();
      case 'updateChatLastMessage':
      case 'updateNewMessage':
      case 'updateMessageSendSucceeded':
        final message = update['message'] ?? update['last_message'];
        if (message is Map &&
            tdInt(message['chat_id']) == chat.id &&
            ((tdInt(message['id']) ?? 0) < _boundary ||
                (searching &&
                    _page.isNotEmpty &&
                    (tdInt(message['id']) ?? 0) <= _page.first.id))) {
          close();
        }
    }
  }

  /// A false result means no page was accepted. An empty successful reply
  /// stops this direction without claiming the server's history is exhausted.
  Future<bool> load({
    required bool Function() stillCurrent,
    bool newer = false,
  }) async {
    if (!(newer ? canGoNewer : canContinue) ||
        _context != null ||
        client._earlierPending) {
      return false;
    }
    _busy = true;
    client._earlierPending = true;
    try {
      if (!stillCurrent() || !current) return false;
      final discussion = _discussion;
      if (discussion != null) return await discussion.load(this, stillCurrent);
      if (newer && _pages.length == 1) {
        if (!client.canSearchHistory(chat)) return false;
        _showLoaded(client._messages[chat.id]!);
        return true;
      }
      final previous = newer ? _pages.elementAt(_pages.length - 2) : null;
      final before = previous?.before ?? _before;
      const limit = 50;
      final scope = filter;
      final answer = await client.engine.send({
        '@type': scope != null ? 'searchChatMessages' : 'getChatHistory',
        'chat_id': chat.id,
        'from_message_id': before,
        'offset': 0,
        'limit': limit,
        if (scope == null) 'only_local': false,
        if (scope != null) ...{
          'query': '',
          'filter': {'@type': scope._tdType},
        },
      });
      if (!stillCurrent() || !current) return false;
      final raw = answer['messages'];
      final next = scope != null
          ? tdDecimalInt(answer['next_from_message_id'])
          : null;
      if (answer['@type'] !=
              (scope != null ? 'foundChatMessages' : 'messages') ||
          scope != null && next == null ||
          raw is! List ||
          raw.length > limit) {
        return false;
      }
      final rows = <TgMessage>[];
      for (final item in raw) {
        if (scope != null && !scope._accepts(item)) return false;
        final row = client._historyRow(item, chat.id);
        if (row == null) return false;
        rows.add(row);
      }
      final cursor = TelegramPolicy.cursor(before, rows, continuation: next);
      if (cursor == null || !stillCurrent() || !current) return false;
      if (cursor.skip) rows.removeAt(0);
      if (previous != null) {
        // A shorter or shifted replay must not skip the intervening rows.
        // Leave the current page and both navigation directions intact.
        if (cursor.next != _pages.last.before ||
            rows.length != previous.length ||
            rows.first.id != previous.newest) {
          return false;
        }
        _pages.removeLast();
      } else if (searching && rows.isNotEmpty) {
        if (_pages.length == maxTelegramMessagesPerChat) _pages.removeFirst();
        _pages.addLast((
          before: before,
          newest: rows.first.id,
          length: rows.length,
        ));
      }
      if (rows.isNotEmpty || scope != null) _page = rows;
      _before = cursor.next;
      _stopped = _before == 0;
      return true;
    } catch (_) {
      return false;
    } finally {
      client._earlierPending = false;
      _busy = false;
    }
  }
}

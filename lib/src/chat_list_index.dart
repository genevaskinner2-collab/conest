part of 'messenger_controller.dart';

/// One panel build. Resolve the conversation once so the first unread
/// marker, visible rows and divider all see the same read position.
class ChatTimeline {
  ChatTimeline(this._controller, String id, {bool group = false})
    : _chat = group
          ? _controller._groupConversation(id)
          : _controller._conversationFor(id);

  final MessengerController _controller;
  final ConversationRecord _chat;
  // Only direct and Saved histories with an owned backing list can reuse
  // search ordinals. Filtering and timestamp ordering are pure for them.
  List<ChatMessage>? get immutableHistory =>
      _chat.kind == ConversationKind.direct && _hasImmutableHistory(_chat)
      ? _chat.messages
      : null;

  // The list preview can prove that filtering and sorting would be no-ops.
  // Its weak key is the entire immutable conversation, including read marks.
  late final _preview = _controller._chatPreviews[_chat];
  late final messages = _preview?.readyForTimeline == true
      ? _chat.messages
      : MessengerController._orderedMessages(_chat);
  late final unreadCount = _preview?.unread ?? messages.where(isUnread).length;
  late final firstUnreadId = _preview?.readyForTimeline == true
      ? _preview!.firstUnreadId
      : messages.where(isUnread).firstOrNull?.id;

  // The group panel interleaves call summaries using wall time, which
  // can disagree with the journal. Only check groups that are opened.
  bool get isChronological {
    final preview = _preview;
    if (preview == null || !preview.readyForTimeline) return _checkTimeOrder();
    // Only the exact immutable history can reuse this result across builds.
    return preview._chronological ??= _checkTimeOrder();
  }

  bool _checkTimeOrder() {
    ActivityCounters.instance.noteRebuild('groupChatTimeOrder');
    DateTime? previous;
    for (final message in messages) {
      final at = message.createdAt;
      if (previous != null && !at.isAfter(previous)) return false;
      previous = at;
    }
    return true;
  }

  bool isUnread(ChatMessage message) =>
      _controller._isUnreadMessageInConversation(_chat, message);
}

class _ChatPreview {
  _ChatPreview({
    required this.last,
    required this.unread,
    required this.readyForTimeline,
    required this.firstUnreadId,
  });

  final ChatMessage? last;
  final int unread;
  final bool readyForTimeline;
  final String? firstUnreadId;
  bool? _chronological;
}

/// Retained only by an open search. Never hold a vault snapshot or create a
/// second copy of the message bodies. The weak key changes on edits and reads.
final class ChatListSearch {
  Expando<_ChatPreview>? _owner;
  Expando<_ChatSearchResult> _results = Expando();

  void _bind(Expando<_ChatPreview> owner) {
    if (identical(_owner, owner)) return;
    if (_owner != null) _results = Expando();
    _owner = owner;
  }
}

typedef _ChatSearchResult = ({
  String query,
  ChatMessage? last,
  ChatMessage? match,
  int unread,
});

/// A single build's lookups. Keep the first match, just like the individual
/// controller getters, and keep direct peers and groups in separate namespaces.
/// Only previews for unchanged immutable histories are reused between builds.
class ChatListIndex {
  ChatListIndex(this._controller, {ChatListSearch? search})
    : _search = search,
      _previews = _controller._chatPreviews,
      _records = _controller._snapshot.reachabilityRecords {
    _search?._bind(_previews);
    final snapshot = _controller._snapshot;
    for (final chat in snapshot.conversations) {
      switch (chat.kind) {
        case ConversationKind.direct:
          _direct.putIfAbsent(chat.peerDeviceId, () => chat);
        case ConversationKind.group:
          _groups.putIfAbsent(chat.id, () => chat);
        case ConversationKind.lanLobby:
          _lobby ??= chat;
      }
    }
  }

  final MessengerController _controller;
  final ChatListSearch? _search;
  final Expando<_ChatPreview> _previews;
  final _direct = <String, ConversationRecord>{};
  ConversationRecord? _lobby;
  final _groups = <String, ConversationRecord>{};
  final List<ContactReachabilityRecord> _records;

  // The lazy list keeps only the presence lookup, never this entire index.
  // Garrison has no presence chips and skips building the table altogether.
  late final reachability = _presenceLookup(
    _records,
    _controller._reachability,
  );

  static ContactReachabilityState Function(String) _presenceLookup(
    List<ContactReachabilityRecord> records,
    ReachabilityTracker tracker,
  ) {
    Map<String, ContactReachabilityRecord> indexStatuses() {
      final statuses = <String, ContactReachabilityRecord>{};
      for (final record in records) {
        statuses.putIfAbsent(record.deviceId, () => record);
      }
      return statuses;
    }

    late final statuses = indexStatuses();
    return (id) => tracker.stateForRecord(statuses[id]);
  }

  int get unreadLanLobbyCount {
    final lobby = _lobby;
    return lobby == null ? 0 : _controller._unreadCountForConversation(lobby);
  }

  // Garrison's rail only needs unread badges, never a sorted preview.
  int unreadGroupCount(String id) {
    final chat = _groups[id];
    if (chat == null) return 0;
    return _previews[chat]?.unread ??
        _controller._unreadCountForConversation(chat);
  }

  ChatMessage? lastDirectMessage(String id) {
    final chat = _direct[id];
    if (chat == null || chat.messages.isEmpty) return null;
    return _summary(_previews, chat, countUnread: false).last;
  }

  // Key by the whole conversation so even a read-mark-only change
  // invalidates the count. Mutable caller-supplied histories always rescan.
  static _ChatPreview _summary(
    Expando<_ChatPreview> previews,
    ConversationRecord chat, {
    bool countUnread = true,
  }) {
    final cacheable = _hasImmutableHistory(chat);
    if (cacheable) {
      final cached = previews[chat];
      if (cached != null) return cached;
    }
    final group = chat.kind == ConversationKind.group;
    final includeUnread = group || countUnread || cacheable;
    ActivityCounters.instance.noteRebuild(
      group ? 'groupChatSummary' : 'directChatSummary',
    );
    // An ordinal can safely be mapped back to a message only while the
    // source list is immutable. Caller-owned views keep their single pass.
    final preview =
        (cacheable ? _project(chat, group) : null) ??
        (group
            ? _groupPreview(chat)
            : _directPreview(chat, countUnread: includeUnread));
    if (cacheable) previews[chat] = preview;
    return preview;
  }

  static _ChatPreview? _project(ConversationRecord chat, bool group) {
    final rows = chat.messages;
    final result = projectConversation(
      rows,
      readThrough: chat.lastReadAt?.microsecondsSinceEpoch,
      facts: (message) {
        if (!MessengerController._isRenderableMessage(message)) return null;
        final journal =
            group &&
            message.groupHistoryLamport != null &&
            message.groupHistoryAuthorDeviceId != null &&
            message.groupHistorySequence != null &&
            message.groupHistoryEventId != null;
        return (
          order: journal
              ? ConversationOrder.journal
              : group
              ? ConversationOrder.legacy
              : ConversationOrder.direct,
          key: journal
              ? message.groupHistoryLamport!
              : message.createdAt.microsecondsSinceEpoch,
          arrived: !message.outbound
              ? message.arrivedAt.microsecondsSinceEpoch
              : null,
        );
      },
    );
    if (result == null) return null;
    final last = result.last;
    final first = result.firstUnread;
    return _ChatPreview(
      last: result.tied
          ? MessengerController._orderedMessages(chat).lastOrNull
          : last == null
          ? null
          : rows[last],
      unread: result.unread,
      readyForTimeline: result.ready,
      firstUnreadId: result.ready && first != null ? rows[first].id : null,
    );
  }

  // Direct timelines sort by timestamp alone. For a unique maximum there
  // is no need to allocate and sort the retained history just for a preview.
  static _ChatPreview _directPreview(
    ConversationRecord chat, {
    required bool countUnread,
  }) {
    ChatMessage? last;
    var tied = false;
    var unread = 0;
    String? firstUnreadId;
    var ready = true;
    for (final message in chat.messages) {
      if (!MessengerController._isRenderableMessage(message)) {
        ready = false;
        continue;
      }
      if (countUnread &&
          MessengerController._isUnreadByArrival(chat, message)) {
        firstUnreadId ??= message.id;
        unread++;
      }
      final order = last == null
          ? 1
          : message.createdAt.compareTo(last.createdAt);
      if (order > 0) {
        last = message;
        tied = false;
      } else {
        ready = false;
        if (order == 0) tied = true;
      }
    }
    // Dart sort is unstable. Defer to the actual timeline for equal maxima.
    if (tied) last = MessengerController._orderedMessages(chat).lastOrNull;
    return _ChatPreview(
      last: last,
      unread: unread,
      readyForTimeline: ready,
      firstUnreadId: ready ? firstUnreadId : null,
    );
  }

  // Group lists need only the last visible message and unread count. The
  // comparator is transitive within all-journal or all-legacy histories;
  // mixed histories retain the exact existing sort, as do equal keys.
  static _ChatPreview _groupPreview(ConversationRecord chat) {
    ChatMessage? last;
    bool? orderedHistory;
    var needsSort = false;
    var unread = 0;
    String? firstUnreadId;
    var ready = true;
    for (final message in chat.messages) {
      if (!MessengerController._isRenderableMessage(message)) {
        ready = false;
        continue;
      }
      if (MessengerController._isUnreadByArrival(chat, message)) {
        firstUnreadId ??= message.id;
        unread++;
      }
      final ordered =
          message.groupHistoryLamport != null &&
          message.groupHistoryAuthorDeviceId != null &&
          message.groupHistorySequence != null &&
          message.groupHistoryEventId != null;
      if (orderedHistory != null && orderedHistory != ordered) needsSort = true;
      orderedHistory ??= ordered;
      if (last == null) {
        last = message;
      } else {
        final comparison = MessengerController._compareGroupTimelineMessages(
          message,
          last,
        );
        if (comparison == 0) needsSort = true;
        if (comparison > 0) {
          last = message;
        } else {
          ready = false;
        }
      }
    }
    if (needsSort) {
      ready = false;
      last = MessengerController._orderedMessages(chat).lastOrNull;
    }
    return _ChatPreview(
      last: last,
      unread: unread,
      readyForTimeline: ready,
      firstUnreadId: ready ? firstUnreadId : null,
    );
  }

  ({
    ChatMessage? last,
    ChatMessage? match,
    int unread,
    bool pinned,
    bool archived,
    bool muted,
    String draft,
  })
  summary(String id, {bool group = false, String query = ''}) {
    final chat = group ? _groups[id] : _direct[id];
    ChatMessage? last;
    ChatMessage? match;
    var unread = 0;
    if (chat != null && chat.messages.isNotEmpty) {
      if (query.isEmpty) {
        final preview = _summary(_previews, chat);
        last = preview.last;
        unread = preview.unread;
      } else {
        final result = _searchSummary(chat, query);
        last = result.last;
        match = result.match;
        unread = result.unread;
      }
    }
    return (
      last: last,
      match: match,
      unread: unread,
      pinned: chat?.pinned ?? false,
      archived: chat?.archived ?? false,
      muted: chat?.mutedAt(_controller._now()) ?? false,
      draft: chat?.draft ?? '',
    );
  }

  _ChatSearchResult _searchSummary(ConversationRecord chat, String query) {
    // Limit retained user input. An arbitrary caller-owned list may mutate
    // without replacing its ConversationRecord, so never memoize those.
    final cache =
        query.length <= 128 &&
            identical(_search?._owner, _previews) &&
            _hasImmutableHistory(chat)
        ? _search?._results
        : null;
    final hit = cache?[chat];
    // Narrowing the query cannot introduce a newer matching message.
    if (hit != null &&
        (query == hit.query ||
            (query.startsWith(hit.query) &&
                (hit.match == null ||
                    hit.match!.bodyPreview.toLowerCase().contains(query))))) {
      return hit;
    }
    ActivityCounters.instance.noteRebuild('chatSearchScan');
    final preview = _previews[chat];
    final result = preview != null && preview.readyForTimeline
        ? (
            query: query,
            last: preview.last,
            match: chat.messages.reversed
                .where((row) => row.bodyPreview.toLowerCase().contains(query))
                .firstOrNull,
            unread: preview.unread,
          )
        : _scanSearch(chat, query);
    if (cache != null) cache[chat] = result;
    return result;
  }

  _ChatSearchResult _scanSearch(ConversationRecord chat, String query) {
    final group = chat.kind == ConversationKind.group;
    ChatMessage? last;
    ChatMessage? match;
    var unread = 0;
    // Search and preview share one pass. Sort only when the timeline's
    // unstable ties or mixed group ordering can affect the result.
    bool? orderedHistory;
    var needsSort = false;
    var lastTied = false;
    var matchTied = false;
    int compare(ChatMessage a, ChatMessage b) => group
        ? MessengerController._compareGroupTimelineMessages(a, b)
        : a.createdAt.compareTo(b.createdAt);
    for (final message in chat.messages) {
      if (!MessengerController._isRenderableMessage(message)) continue;
      if (MessengerController._isUnreadByArrival(chat, message)) {
        unread++;
      }
      if (group) {
        final ordered =
            message.groupHistoryLamport != null &&
            message.groupHistoryAuthorDeviceId != null &&
            message.groupHistorySequence != null &&
            message.groupHistoryEventId != null;
        if (orderedHistory != null && orderedHistory != ordered) {
          needsSort = true;
        }
        orderedHistory ??= ordered;
      }
      final order = last == null ? 1 : compare(message, last);
      if (order > 0) {
        last = message;
        lastTied = false;
      } else if (order == 0) {
        lastTied = true;
      }
      if (message.bodyPreview.toLowerCase().contains(query)) {
        final matchOrder = match == null ? 1 : compare(message, match);
        if (matchOrder > 0) {
          match = message;
          matchTied = false;
        } else if (matchOrder == 0) {
          matchTied = true;
        }
      }
    }
    if (needsSort || lastTied || matchTied) {
      final messages = MessengerController._orderedMessages(chat);
      last = messages.lastOrNull;
      match = null;
      for (final message in messages.reversed) {
        if (message.bodyPreview.toLowerCase().contains(query)) {
          match = message;
          break;
        }
      }
    }
    return (query: query, last: last, match: match, unread: unread);
  }
}

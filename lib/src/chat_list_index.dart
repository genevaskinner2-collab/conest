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
      : _controller._chatPreviews.ordered(_chat);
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

ConversationFact _previewFact(ChatMessage message, bool group) {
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
    arrived: message.outbound ? null : message.arrivedAt.microsecondsSinceEpoch,
  );
}

// Each profile owns its two weak indexes. Badge-only surfaces never need
// timeline sorting, even for mixed group journals and timestamp ties.
class _ChatPreviews {
  final _full = Expando<_ChatPreview>();
  final _badges = Expando<int>();
  final _timeline = HistoryTimeline<ChatMessage>();

  List<ChatMessage> ordered(ConversationRecord chat, {bool copy = false}) {
    final group = chat.kind == ConversationKind.group;
    final result = _full[chat]?.readyForTimeline == true
        ? chat.messages
        : _timeline.view(
            chat.messages,
            immutable: _hasImmutableHistory(chat),
            group: group,
            facts: (message) =>
                MessengerController._isRenderableMessage(message)
                ? _previewFact(message, group)
                : null,
            compare: group
                ? MessengerController._compareGroupTimelineMessages
                : (a, b) => a.createdAt.compareTo(b.createdAt),
          );
    if (result == null) return MessengerController._orderedMessages(chat);
    return copy ? List<ChatMessage>.of(result, growable: false) : result;
  }

  _ChatPreview? operator [](ConversationRecord chat) => _full[chat];
  void operator []=(ConversationRecord chat, _ChatPreview value) {
    _full[chat] = value;
    _badges[chat] = null;
  }

  int unread(MessengerController controller, ConversationRecord chat) {
    if (chat.messages.isEmpty) return 0;
    final cacheable = _hasImmutableHistory(chat);
    if (cacheable) {
      final hit = _full[chat]?.unread ?? _badges[chat];
      if (hit != null) return hit;
    }
    ActivityCounters.instance.noteRebuild('unreadBadgeScan');
    var count = 0;
    for (final row in chat.messages) {
      if (controller._isUnreadMessageInConversation(chat, row)) count++;
    }
    if (cacheable) _badges[chat] = count;
    return count;
  }

  // Receipts cannot alter order, visibility or unread boundaries. Carry a
  // preview only when its referenced last row can be replaced exactly.
  void receipted(
    ConversationRecord chat,
    ConversationRecord next,
    int replaced,
  ) {
    _timeline.receipted(chat.messages, next.messages);
    final old = _full[chat];
    if (old == null || replaced < 0) {
      _badges[next] = old?.unread ?? _badges[chat];
      return;
    }
    if (!identical(old.last, chat.messages[replaced])) {
      _full[next] = old;
      return;
    }
    _full[next] = _ChatPreview(
      last: next.messages[replaced],
      unread: old.unread,
      readyForTimeline: old.readyForTimeline,
      firstUnreadId: old.firstUnreadId,
      extendable: old.extendable,
    ).._chronological = old._chronological;
  }

  // Called exclusively for a known append to the exact immutable prefix.
  // Never move the old entry: an open index still reads its old snapshot.
  void appended(
    MessengerController controller,
    ConversationRecord chat,
    ConversationRecord next,
    ChatMessage row,
  ) {
    final prior = _full[chat];
    if (prior == null) {
      final count = _badges[chat];
      if (count != null) {
        _badges[next] =
            count +
            (controller._isUnreadMessageInConversation(next, row) ? 1 : 0);
      }
      return;
    }
    if (!prior.extendable) return;
    final group = chat.kind == ConversationKind.group;
    final last = prior.last;
    final step = advanceConversation(
      last == null ? null : _previewFact(last, group),
      MessengerController._isRenderableMessage(row)
          ? _previewFact(row, group)
          : null,
      readThrough: next.lastReadAt?.microsecondsSinceEpoch,
    );
    if (step == null) return;
    final ready = prior.readyForTimeline && step.latest;
    _full[next] = _ChatPreview(
      last: step.latest ? row : last,
      unread: prior.unread + (step.unread ? 1 : 0),
      readyForTimeline: ready,
      firstUnreadId: ready
          ? prior.firstUnreadId ?? (step.unread ? row.id : null)
          : null,
      extendable: true,
    );
  }
}

class _ChatPreview {
  _ChatPreview({
    required this.last,
    required this.unread,
    required this.readyForTimeline,
    required this.firstUnreadId,
    required this.extendable,
  });

  final ChatMessage? last;
  final int unread;
  final bool readyForTimeline;
  final String? firstUnreadId;
  final bool extendable;
  bool? _chronological;
}

/// Retained only by an open search. Never hold a vault snapshot or create a
/// second copy of the message bodies. The weak key changes on edits and reads.
final class ChatListSearch {
  _ChatPreviews? _owner;
  Expando<_ChatSearchResult> _results = Expando();

  void _bind(_ChatPreviews owner) {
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
  final _ChatPreviews _previews;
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
    _ChatPreviews previews,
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
      facts: (message) => MessengerController._isRenderableMessage(message)
          ? _previewFact(message, group)
          : null,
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
      extendable: !result.tied,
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
      extendable: !tied,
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
      extendable: !needsSort,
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

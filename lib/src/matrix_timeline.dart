/// Turns raw Matrix room events into display items: edits replace the
/// original's content, reactions and redactions attach to their targets, and
/// events that could not be decrypted become placeholders.
library;

import 'dart:collection';

enum MatrixItemKind {
  text,
  notice,
  emote,
  image,
  file,
  audio,
  video,
  location,
  undecryptable,
  redacted,
  unsupported,

  /// Someone joined, left, was invited, kicked or banned, or changed their
  /// name or picture. Shown only when the user turns it on.
  membership,
}

/// A message-like event as the UI shows it.
class MatrixTimelineItem {
  MatrixTimelineItem({
    required this.eventId,
    required this.sender,
    required this.timestamp,
    required this.kind,
    this.body = '',
    this.replyToEventId,
    this.media,
    this.mimeType,
    this.fileName,
    this.sizeBytes,
    this.edited = false,
  });

  final String eventId;
  final String sender;
  final DateTime timestamp;
  MatrixItemKind kind;
  String body;
  String? replyToEventId;

  /// The content's `url`/`file` pair, passed back to the native download.
  Map<String, dynamic>? media;
  String? mimeType;
  String? fileName;
  int? sizeBytes;
  bool edited;

  /// Server time of the edit currently shown; an older edit arriving later
  /// (history loads newest first) never overrides it.
  int _editedAtMs = -1;

  /// Changes whenever visible message content is replaced or redacted.
  int get contentRevision => _contentRevision;
  int _contentRevision = 0;

  /// Reaction key → senders.
  final Map<String, Set<String>> reactions = {};
}

class MatrixTimeline {
  final List<MatrixTimelineItem> _items = [];
  final Map<String, MatrixTimelineItem> _byId = {};
  int _prepended = 0;

  // Null until any membership event exists. A join that becomes a bubble
  // changes the grouping inside otherwise stable history.
  Object? _membershipLayout;

  /// The event id of [sender]'s [key] reaction on [eventId], if any.
  String? reactionEventId(String eventId, String key, String sender) {
    for (final entry in _reactions.entries) {
      if (entry.value == (eventId, key, sender)) return entry.key;
    }
    return null;
  }

  /// Reaction event id → (target id, key, sender), so a redacted reaction can
  /// be removed again.
  final Map<String, (String, String, String)> _reactions = {};

  /// Edits, reactions and redactions whose target has not been seen yet
  /// (older history not loaded); applied when the target arrives.
  final Map<String, List<Map<String, dynamic>>> _orphans = {};
  final Set<String> _seen = {};

  /// Oldest first.
  List<MatrixTimelineItem> get items => List.unmodifiable(_items);

  bool get isEmpty => _items.isEmpty;

  /// Refresh the room view's index in place when its grouping still fits.
  /// Each open view owns its own index, never retained by the timeline.
  MatrixTimelineRows displayRows({
    required bool showMembership,
    MatrixTimelineRows? reuse,
  }) {
    final rows =
        reuse != null &&
            identical(reuse._timeline, this) &&
            reuse._showMembership == showMembership &&
            identical(reuse._layout, _membershipLayout)
        ? reuse
        : MatrixTimelineRows._(this, showMembership);
    rows._refresh();
    return rows;
  }

  /// Inbox previews need just the newest displayable item, even in a room
  /// with many older pages. Keep the mutable list inside the timeline.
  MatrixTimelineItem? lastVisible({required bool showMembership}) {
    for (var index = _items.length - 1; index >= 0; index--) {
      final item = _items[index];
      if (showMembership || item.kind != MatrixItemKind.membership) return item;
    }
    return null;
  }

  Iterable<String> visibleBodies({required bool showMembership}) sync* {
    for (final item in _items) {
      if (showMembership || item.kind != MatrixItemKind.membership) {
        yield item.body;
      }
    }
  }

  MatrixTimelineItem? operator [](String eventId) => _byId[eventId];

  /// Adds newer events (sync) in order.
  void appendAll(Iterable<Map<String, dynamic>> events) {
    for (final event in events) {
      _add(event, appendTo: _items);
    }
  }

  /// Adds a page of older events, as `/messages` returns them (newest
  /// first).
  void prependPage(Iterable<Map<String, dynamic>> newestFirst) {
    // The service supplies a materialized page. Resolve relationships and
    // duplicates in delivery order, reversing only the accepted display
    // items. Shift the loaded history once instead of once per event.
    // A lazy producer can inspect the timeline between yields.
    final page = newestFirst is List ? <MatrixTimelineItem>[] : null;
    try {
      for (final event in newestFirst) {
        _add(event, appendTo: page);
      }
    } finally {
      // Keep any rows already in the ID index if the input throws.
      if (page != null && page.isNotEmpty) {
        // insertAll would materialize another list for page.reversed.
        for (var i = 0, j = page.length - 1; i < j; i++, j--) {
          final item = page[i];
          page[i] = page[j];
          page[j] = item;
        }
        _items.insertAll(0, page);
        _prepended += page.length;
      }
    }
  }

  void _add(
    Map<String, dynamic> event, {
    required List<MatrixTimelineItem>? appendTo,
  }) {
    final eventId = event['event_id'];
    final type = event['type'];
    if (eventId is! String || type is! String) return;
    if (type != 'm.room.redaction' && type != 'm.reaction') {
      const limit = 8640000000000000;
      final ts = event['origin_server_ts'];
      if (ts is! int || ts < -limit || ts > limit) return;
    }
    if (!_seen.add(eventId)) return;
    final content = event['content'];
    final relation = content is Map<String, dynamic>
        ? content['m.relates_to']
        : null;
    final relType = relation is Map<String, dynamic>
        ? relation['rel_type']
        : null;
    final target = relation is Map<String, dynamic>
        ? relation['event_id']
        : null;

    if (type == 'm.reaction' || type == 'm.room.redaction') {
      final targetId = type == 'm.room.redaction'
          ? (event['redacts'] ??
                (content is Map<String, dynamic> ? content['redacts'] : null))
          : target;
      if (targetId is String) _applyOrPark(targetId, event);
      return;
    }
    if (type == 'm.room.message' &&
        relType == 'm.replace' &&
        target is String) {
      _applyOrPark(target, event);
      return;
    }
    final item = _itemFor(event, eventId, type);
    if (item == null) return;
    _byId[eventId] = item;
    if (item.kind == MatrixItemKind.membership) _membershipLayout ??= Object();
    if (appendTo == null) {
      _items.insert(0, item);
      _prepended++;
    } else {
      appendTo.add(item);
    }
    for (final pending in _orphans.remove(eventId) ?? const []) {
      _apply(item, pending);
    }
  }

  void _applyOrPark(String targetId, Map<String, dynamic> event) {
    final item = _byId[targetId];
    if (item != null) {
      _apply(item, event);
      return;
    }
    final reaction = _reactions[targetId];
    if (reaction != null && event['type'] == 'm.room.redaction') {
      final (itemId, key, sender) = reaction;
      _byId[itemId]?.reactions[key]?.remove(sender);
      _byId[itemId]?.reactions.removeWhere((_, senders) => senders.isEmpty);
      _reactions.remove(targetId);
      return;
    }
    _orphans.putIfAbsent(targetId, () => []).add(event);
  }

  void _apply(MatrixTimelineItem item, Map<String, dynamic> event) {
    final content = event['content'];
    switch (event['type']) {
      case 'm.reaction':
        final key = (content as Map?)?['m.relates_to']?['key'];
        final sender = event['sender'];
        final reactionId = event['event_id'];
        if (reactionId is! String) return;
        final pending = _orphans[reactionId];
        if (pending?.any((e) => e['type'] == 'm.room.redaction') ?? false) {
          pending!.removeWhere((e) => e['type'] == 'm.room.redaction');
          if (pending.isEmpty) _orphans.remove(reactionId);
          return;
        }
        if (item.kind == MatrixItemKind.redacted) return;
        if (key is String && sender is String) {
          item.reactions.putIfAbsent(key, () => {}).add(sender);
          _reactions[reactionId] = (item.eventId, key, sender);
        }
      case 'm.room.redaction':
        if (item.kind == MatrixItemKind.membership) {
          _membershipLayout = Object();
        }
        item._contentRevision++;
        item
          ..kind = MatrixItemKind.redacted
          ..body = ''
          ..media = null
          ..fileName = null
          ..mimeType = null
          ..sizeBytes = null
          ..replyToEventId = null;
        item.reactions.clear();
      case 'm.room.message':
        // Only the original sender may edit a message.
        if (event['sender'] != item.sender ||
            item.kind == MatrixItemKind.redacted) {
          return;
        }
        final replacement = (content as Map?)?['m.new_content'];
        final editedAt = event['origin_server_ts'];
        if (replacement is Map<String, dynamic> &&
            editedAt is int &&
            editedAt >= item._editedAtMs) {
          final reply = item.replyToEventId;
          if (item.kind == MatrixItemKind.membership) {
            _membershipLayout = Object();
          }
          _fill(item, replacement);
          item
            ..replyToEventId = reply
            ..edited = true
            .._editedAtMs = editedAt;
        }
    }
  }

  MatrixTimelineItem? _itemFor(
    Map<String, dynamic> event,
    String eventId,
    String type,
  ) {
    final sender = event['sender'];
    final ts = event['origin_server_ts'];
    if (sender is! String || ts is! int) return null;
    final item = MatrixTimelineItem(
      eventId: eventId,
      sender: sender,
      timestamp: DateTime.fromMillisecondsSinceEpoch(ts, isUtc: true),
      kind: MatrixItemKind.unsupported,
    );
    final content = event['content'];
    if (type == 'm.room.encrypted') {
      item.kind = MatrixItemKind.undecryptable;
      return item;
    }
    if (type == 'm.room.member') {
      final text = _membershipText(event);
      if (text == null) return null;
      item
        ..kind = MatrixItemKind.membership
        ..body = text;
      return item;
    }
    if (type != 'm.room.message' && type != 'm.sticker') return null;
    if (content is! Map<String, dynamic> || content.isEmpty) {
      // A redacted message keeps its id but loses its content.
      item.kind = MatrixItemKind.redacted;
      return item;
    }
    _fill(item, content, sticker: type == 'm.sticker');
    return item;
  }

  void _fill(
    MatrixTimelineItem item,
    Map<String, dynamic> content, {
    bool sticker = false,
  }) {
    item._contentRevision++;
    final body = content['body'];
    // Only a reply carries the quoted fallback; a message that merely
    // starts with a quote keeps it.
    final relation = content['m.relates_to'];
    final reply = relation is Map ? relation['m.in_reply_to'] : null;
    final target = reply is Map ? reply['event_id'] : null;
    final isReply = target is String && target.trim().isNotEmpty;
    if (isReply) item.replyToEventId = target;
    item.body = body is! String
        ? ''
        : isReply
        ? _stripReplyFallback(body)
        : body;
    final msgtype = sticker ? 'm.image' : content['msgtype'];
    item.kind = switch (msgtype) {
      'm.text' => MatrixItemKind.text,
      'm.notice' => MatrixItemKind.notice,
      'm.emote' => MatrixItemKind.emote,
      'm.image' => MatrixItemKind.image,
      'm.file' => MatrixItemKind.file,
      'm.audio' => MatrixItemKind.audio,
      'm.video' => MatrixItemKind.video,
      'm.location' => MatrixItemKind.location,
      _ => MatrixItemKind.unsupported,
    };
    final url = content['url'];
    final file = content['file'];
    item.media = file is Map<String, dynamic>
        ? {'file': file}
        : url is String
        ? {'url': url}
        : null;
    final info = content['info'];
    if (info is Map<String, dynamic>) {
      final mime = info['mimetype'];
      final size = info['size'];
      final validSize = size is num && size.isFinite && size >= 0;
      item.mimeType = mime is String ? mime : null;
      item.sizeBytes = validSize ? size.toInt() : null;
    } else {
      // Edits reuse the item, so discard metadata from the previous file.
      item.mimeType = null;
      item.sizeBytes = null;
    }
    final fileName = content['filename'];
    item.fileName = fileName is String
        ? fileName
        : item.media != null
        ? item.body
        : null;
  }

  /// Replies quote the original as `> <@sender> ...` lines followed by a
  /// blank line; the reply itself is shown separately.
  static String _stripReplyFallback(String body) {
    if (!body.startsWith('> <') && !body.startsWith('> * <')) return body;
    final lines = body.split('\n');
    var index = 0;
    while (index < lines.length && lines[index].startsWith('>')) {
      index++;
    }
    if (index < lines.length && lines[index].isEmpty) index++;
    return lines.sublist(index).join('\n');
  }

  /// What a membership event changed, as Element words it; null when
  /// nothing visible changed.
  static String? _membershipText(Map<String, dynamic> event) {
    final content = event['content'];
    if (content is! Map<String, dynamic>) return null;
    final target = event['state_key'];
    final sender = event['sender'];
    if (target is! String) return null;
    final unsigned = event['unsigned'];
    final previous = unsigned is Map<String, dynamic>
        ? unsigned['prev_content']
        : null;
    final before = previous is Map<String, dynamic> ? previous : const {};
    String nameOf(Map<dynamic, dynamic> data, String fallback) {
      final name = data['displayname'];
      return name is String && name.trim().isNotEmpty ? name : fallback;
    }

    final name = nameOf(content, nameOf(before, target));
    final now = content['membership'];
    final was = before['membership'];
    final byOther = sender is String && sender != target;
    switch (now) {
      case 'join' when was == 'join':
        final oldName = nameOf(before, target);
        if (oldName != name) return '$oldName changed their name to $name';
        if (before['avatar_url'] != content['avatar_url']) {
          return '$name changed their profile picture';
        }
        return null;
      case 'join':
        return '$name joined';
      case 'invite':
        return '$name was invited';
      case 'leave' when was == 'invite' && !byOther:
        return '$name declined the invitation';
      case 'leave' when byOther && was == 'ban':
        return '$name was unbanned';
      case 'leave' when byOther:
        return '$name was removed';
      case 'leave':
        return '$name left';
      case 'ban':
        return '$name was banned';
      case 'knock':
        return '$name asked to join';
      default:
        return null;
    }
  }
}

/// Oldest-first rows for one open room. Each row points to its final item
/// so dates and receipts use the last event even for a collapsed group.
final class MatrixTimelineRows {
  MatrixTimelineRows._(this._timeline, this._showMembership)
    : _layout = _timeline._membershipLayout,
      _origin = -_timeline._prepended,
      _ends = _timeline._membershipLayout == null ? null : ListQueue<int>();

  final MatrixTimeline _timeline;
  final bool _showMembership;
  final Object? _layout;
  final int _origin;

  // Signed positions never move: history extends left of zero and sync
  // extends right. In rooms without joins/leaves, every item is a row.
  final ListQueue<int>? _ends;
  int _older = 0;
  int _newer = 0;

  int get length => _ends?.length ?? _older + _newer;

  MatrixTimelineItem _item(int position) =>
      _timeline._items[_timeline._prepended + position];

  int _end(int row) {
    RangeError.checkValidIndex(row, this, 'row', length);
    return _ends?.elementAt(row) ?? row - _older;
  }

  MatrixTimelineItem operator [](int row) => _item(_end(row));

  /// Lazy and fixed to the group as drawn. A collapsed summary only needs
  /// the first two names, even if a large room had thousands of changes.
  ({MatrixTimelineItem anchor, Iterable<MatrixTimelineItem> items})
  membershipAt(int row) {
    final end = _end(row);
    if (!_showMembership || _item(end).kind != MatrixItemKind.membership) {
      throw StateError('Expected a membership row');
    }
    final start = row == 0 ? -_older : _end(row - 1) + 1;
    // Keep the same expansion key when either end of this run grows.
    // Its member nearest the original page stays in place.
    return (
      anchor: _item(_origin.clamp(start, end).toInt()),
      items: Iterable.generate(end - start + 1, (i) => _item(start + i)),
    );
  }

  void _refresh() {
    final older = _timeline._prepended;
    final newer = _timeline._items.length - older;
    final ends = _ends;
    if (ends != null) {
      for (var i = _newer; i < newer; i++) {
        if (_item(i).kind == MatrixItemKind.membership) {
          if (!_showMembership) continue;
          if (ends.isNotEmpty &&
              _item(ends.last).kind == MatrixItemKind.membership) {
            ends.removeLast();
          }
        }
        ends.addLast(i);
      }
      for (var i = -_older - 1; i >= -older; i--) {
        if (_item(i).kind == MatrixItemKind.membership &&
            (!_showMembership ||
                ends.isNotEmpty &&
                    _item(ends.first).kind == MatrixItemKind.membership)) {
          // Extending the first group leaves its last event unchanged.
          continue;
        }
        ends.addFirst(i);
      }
    }
    _older = older;
    _newer = newer;
  }
}

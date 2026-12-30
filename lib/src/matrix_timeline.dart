/// Turns raw Matrix room events into display items: edits replace the
/// original's content, reactions and redactions attach to their targets, and
/// events that could not be decrypted become placeholders.
library;

import 'dart:collection';

part 'matrix_thread.dart';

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

// Only these display fields can change. Identity, sender, timestamp, reply
// target and reactions belong to the original event.
typedef _Content = ({
  MatrixItemKind kind,
  String body,
  Map<String, dynamic>? media,
  String? mimeType,
  String? fileName,
  int? sizeBytes,
});

typedef _Edit = ({
  String id,
  String sender,
  String target,
  int timestamp,
  int order,
  _Content content,
});

// Keep the reverse index and the ordered candidates only for edited rows.
// Removing successive winners must not rescan the entire edit history.
final class _EditHistory {
  _Content? original;
  final candidates = SplayTreeSet<_Edit>((a, b) {
    final time = a.timestamp.compareTo(b.timestamp);
    return time != 0 ? time : a.order.compareTo(b.order);
  });
}

// A receipt may reference an edit or reaction. A single ID index handles
// deduplication and gives the next display position for either event kind.
sealed class _TimelineEvent {
  int get _after;
}

final class _HiddenEvent implements _TimelineEvent {
  _HiddenEvent(this._after);
  @override
  final int _after;
}

/// A message-like event as the UI shows it.
class MatrixTimelineItem implements _TimelineEvent {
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
  String? _threadRoot;
  String? get threadRoot => _threadRoot;
  bool _hasRelation = false;

  bool get canStartThread =>
      !_hasRelation &&
      _threadId(eventId) &&
      kind != MatrixItemKind.redacted &&
      kind != MatrixItemKind.undecryptable &&
      kind != MatrixItemKind.membership &&
      kind != MatrixItemKind.unsupported;

  static bool _threadId(String value) =>
      value.length > 1 && value.startsWith(r'$') && value.trim() == value;

  /// The content's `url`/`file` pair, passed back to the native download.
  Map<String, dynamic>? media;
  String? mimeType;
  String? fileName;
  int? sizeBytes;
  bool edited;
  bool _sticker = false;

  // Body alone or a repeated filename denotes an uncaptioned attachment.
  String? get attachmentCaption =>
      fileName?.isNotEmpty == true && fileName != body && body.isNotEmpty
      ? body
      : null;

  _Content get _content => (
    kind: kind,
    body: body,
    media: media,
    mimeType: mimeType,
    fileName: fileName,
    sizeBytes: sizeBytes,
  );

  set _content(_Content value) {
    kind = value.kind;
    body = value.body;
    media = value.media;
    mimeType = value.mimeType;
    fileName = value.fileName;
    sizeBytes = value.sizeBytes;
    _contentRevision++;
  }

  /// Changes whenever visible message content is replaced or redacted.
  int get contentRevision => _contentRevision;
  int _contentRevision = 0;
  // Signed positions never move as history grows at either end.
  int _position = 0;
  @override
  int get _after => _position + 1;

  /// Reaction key → senders.
  final Map<String, Set<String>> reactions = {};
}

// Several events may represent the same visible reaction. Keep delivery
// order so removing one event can expose the next surviving ID directly.
final class _Reaction extends LinkedListEntry<_Reaction> {
  _Reaction(this.id, this.group);

  final String id;
  final (String, String, String) group;
}

class MatrixTimeline {
  // Both ends grow by appending. Negative signed positions address the
  // earlier pages in delivery order, starting at -1.
  final List<MatrixTimelineItem> _older = [];
  final List<MatrixTimelineItem> _newer = [];
  final _events = <String, _TimelineEvent>{};

  final _threads = <String, MatrixThread>{};
  MatrixThread? thread(String root) => _threads[root];

  // Signed positions remain stable while sync appends or history prepends.
  // Search can process a bounded window without copying the entire room.
  int get oldestPosition => -_older.length;
  int get newestPosition => _newer.length - 1;
  MatrixTimelineItem atPosition(int position) =>
      position < 0 ? _older[-position - 1] : _newer[position];
  int? positionOf(String eventId) => this[eventId]?._position;

  /// Existing searchable fields changed, independently of newly added rows.
  int get searchRevision => _searchRevision;
  int _searchRevision = 0;

  /// New IDs include hidden reactions and quote targets. An overlapping
  /// page can also redact an existing message or edit without adding an ID.
  int get displayRevision => _events.length + _searchRevision;

  // Null until any membership event exists. A join that becomes a bubble
  // changes the grouping inside otherwise stable history.
  Object? _membershipLayout;

  /// The event id of [sender]'s [key] reaction on [eventId], if any.
  String? reactionEventId(String eventId, String key, String sender) =>
      _reactionGroups[(eventId, key, sender)]?.first.id;

  final _reactionGroups = <(String, String, String), LinkedList<_Reaction>>{};
  final _reactions = <String, _Reaction>{};

  final Map<String, _Edit> _edits = {};
  final Map<String, _EditHistory> _history = {};

  /// The SDK always rebuilds a caption edit from the original message.
  /// Never let that restore an attachment replaced by another client.
  bool canEditAttachment(MatrixTimelineItem item) {
    if (!identical(this[item.eventId], item) ||
        item._sticker ||
        !MatrixTimelineItem._threadId(item.eventId) ||
        item.fileName?.trim().isNotEmpty != true ||
        item.media == null ||
        !const {
          MatrixItemKind.image,
          MatrixItemKind.file,
          MatrixItemKind.audio,
          MatrixItemKind.video,
        }.contains(item.kind)) {
      return false;
    }
    final file = item.media!['file'];
    final url = file is Map ? file['url'] : item.media!['url'];
    if (url is! String || !url.startsWith('mxc://')) return false;
    final original = _history[item.eventId]?.original;
    return original == null ||
        (original.kind == item.kind &&
            original.fileName == item.fileName &&
            original.sizeBytes == item.sizeBytes &&
            original.mimeType == item.mimeType &&
            _sameMedia(original.media, item.media));
  }

  // The SDK serializes key_ops as decrypt, encrypt. The original sender
  // may have used the opposite order. Compare the complete descriptor
  // without encoding keys into new JSON strings for each action.
  static bool _sameMedia(Object? a, Object? b) {
    if (a is! Map || b is! Map) return a == b;
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key)) return false;
      final left = a[key];
      final right = b[key];
      if (key == 'key_ops' && left is List && right is List) {
        if (left.length != right.length ||
            !left.toSet().containsAll(right) ||
            !right.toSet().containsAll(left)) {
          return false;
        }
      } else if (!_sameMedia(left, right)) {
        return false;
      }
    }
    return true;
  }

  /// Older targets may arrive in another page. Retain the redacted IDs,
  /// never a caller's mutable copy of a redaction or replacement event.
  final _pendingRedactions = <String>{};
  final _pendingReactions =
      <String, List<({String id, String key, String sender})>>{};

  /// Oldest first.
  List<MatrixTimelineItem> get items => List.unmodifiable(_inOrder);

  Iterable<MatrixTimelineItem> get _inOrder =>
      _older.isEmpty ? _newer : _older.reversed.followedBy(_newer);

  bool get isEmpty => _older.isEmpty && _newer.isEmpty;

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

  // A signed cursor can resume at the next older page if so far the room
  // has only joins. Later joins do not invalidate a visible message.
  int? _previewPosition;

  MatrixTimelineItem? lastVisible({required bool showMembership}) {
    if (showMembership || _membershipLayout == null) {
      return _newer.lastOrNull ?? _older.firstOrNull;
    }
    var position = _previewPosition ?? newestPosition;
    while (position >= oldestPosition) {
      final item = atPosition(position);
      if (item.kind != MatrixItemKind.membership) {
        _previewPosition = position;
        return item;
      }
      position--;
    }
    _previewPosition = position;
    return null;
  }

  Iterable<String> visibleBodies({required bool showMembership}) sync* {
    for (final item in _inOrder) {
      if (showMembership || item.kind != MatrixItemKind.membership) {
        yield item.body;
      }
    }
  }

  MatrixTimelineItem? operator [](String eventId) {
    final event = _events[eventId];
    return event is MatrixTimelineItem ? event : null;
  }

  /// Older pages cannot restore a known reaction, edit or redacted event.
  bool mayLoadQuote(String id) =>
      id.length <= 255 &&
      MatrixTimelineItem._threadId(id) &&
      !_events.containsKey(id) &&
      !_pendingRedactions.contains(id);

  /// A saved message or replacement must not resurface after its
  /// redaction arrived over live sync or an independent history page.
  bool allowsCachedMessage(String id) {
    if (_pendingRedactions.contains(id)) return false;
    final event = _events[id];
    return event == null ||
        _edits.containsKey(id) ||
        event is MatrixTimelineItem && event.kind != MatrixItemKind.redacted;
  }

  /// Adds newer events (sync) in order.
  void appendAll(Iterable<Map<String, dynamic>> events) {
    for (final event in events) {
      _add(event, older: false);
    }
  }

  /// Adds a page of older events, as `/messages` returns them (newest
  /// first).
  void prependPage(Iterable<Map<String, dynamic>> newestFirst) {
    // Resolve relations and publish each accepted event in delivery order.
    // Earlier events never shift the rest of the loaded history.
    for (final event in newestFirst) {
      _add(event, older: true);
    }
  }

  // A page can overlap live sync after the server has stripped an event.
  // A nested redaction can omit its target. If either room-version spelling
  // is present, it must agree with the enclosing event, never another row.
  static bool _removedCopy(Map<String, dynamic> event, String eventId) {
    final unsigned = event['unsigned'];
    final reason = unsigned is Map ? unsigned['redacted_because'] : null;
    if (reason case {
      'type': 'm.room.redaction',
      'event_id': final String id,
      'sender': final String sender,
      'origin_server_ts': int(),
      'content': final Map details,
    }) {
      return id.trim().isNotEmpty &&
          id != eventId &&
          sender.trim().isNotEmpty &&
          (!reason.containsKey('redacts') || reason['redacts'] == eventId) &&
          (!details.containsKey('redacts') || details['redacts'] == eventId);
    }
    return false;
  }

  void _add(Map<String, dynamic> event, {required bool older}) {
    final eventId = event['event_id'];
    final type = event['type'];
    if (eventId is! String || eventId.trim().isEmpty || type is! String) return;
    if (type != 'm.room.redaction' && type != 'm.reaction') {
      const limit = 8640000000000000;
      final ts = event['origin_server_ts'];
      if (ts is! int || ts < -limit || ts > limit) return;
    }
    final content = event['content'];
    final removed =
        content is Map &&
        content.isEmpty &&
        (type == 'm.room.message' ||
            type == 'm.sticker' ||
            type == 'm.room.encrypted') &&
        _removedCopy(event, eventId);
    if (_events.containsKey(eventId)) {
      if (!removed) return;
      final item = this[eventId];
      final edit = _edits[eventId];
      if ((item == null && (edit == null || type == 'm.sticker')) ||
          item?.kind == MatrixItemKind.membership) {
        return;
      }
      if (event['sender'] == (item?.sender ?? edit?.sender) &&
          event['origin_server_ts'] ==
              (item?.timestamp.millisecondsSinceEpoch ?? edit?.timestamp)) {
        _redact(eventId);
      }
      return;
    }
    final position = older ? oldestPosition : newestPosition + 1;
    final redacted = _pendingRedactions.remove(eventId) || removed;
    final reactions = _pendingReactions.remove(eventId);
    final relation = content is Map<String, dynamic>
        ? content['m.relates_to']
        : null;
    final relType = relation is Map<String, dynamic>
        ? relation['rel_type']
        : null;
    final target = relation is Map<String, dynamic>
        ? relation['event_id']
        : null;

    if (type == 'm.room.redaction') {
      _events[eventId] = _HiddenEvent(position);
      _discardEdits(eventId);
      final targetId =
          event['redacts'] ??
          (content is Map<String, dynamic> ? content['redacts'] : null);
      if (targetId is String) _redact(targetId);
      return;
    }
    if (type == 'm.reaction') {
      _events[eventId] = _HiddenEvent(position);
      _discardEdits(eventId);
      if (redacted ||
          relType != 'm.annotation' ||
          target is! String ||
          _pendingRedactions.contains(target)) {
        return;
      }
      final key = relation['key'];
      final sender = event['sender'];
      if (key is! String || sender is! String) return;
      final item = this[target];
      if (item != null) {
        _applyReaction(item, eventId, key, sender);
      } else if (!_events.containsKey(target)) {
        _pendingReactions.putIfAbsent(target, () => []).add((
          id: eventId,
          key: key,
          sender: sender,
        ));
      }
      return;
    }
    if (type == 'm.room.message' && relType == 'm.replace') {
      _events[eventId] = _HiddenEvent(position);
      _discardEdits(eventId);
      // A redaction can precede both the edit and the original in history.
      if (redacted) return;
      final replacement = content['m.new_content'];
      final sender = event['sender'];
      if (target is! String ||
          target.trim().isEmpty ||
          sender is! String ||
          sender.trim().isEmpty ||
          replacement is! Map<String, dynamic> ||
          replacement['body'] is! String) {
        return;
      }
      final msgtype = replacement['msgtype'];
      if (msgtype is! String || msgtype.trim().isEmpty) return;
      _addEdit(
        eventId,
        target,
        sender,
        event['origin_server_ts'] as int,
        replacement,
      );
      return;
    }
    final item = _itemFor(event, eventId, type);
    if (item == null) {
      _events[eventId] = _HiddenEvent(position);
      _discardEdits(eventId);
      return;
    }
    _events[eventId] = item;
    item._position = older ? position - 1 : position;
    if (item.kind == MatrixItemKind.membership) _membershipLayout ??= Object();
    if (older) {
      _older.add(item);
    } else {
      _newer.add(item);
      if (item.kind != MatrixItemKind.membership) _previewPosition = null;
    }
    if (redacted || item.kind == MatrixItemKind.redacted) {
      item._threadRoot = null;
      _redact(eventId);
      return;
    }
    if (item.threadRoot case final root?) {
      _threads.putIfAbsent(root, MatrixThread._)._add(item, older);
    }
    if (reactions != null) {
      for (final reaction in reactions) {
        if (_pendingRedactions.remove(reaction.id)) continue;
        _applyReaction(item, reaction.id, reaction.key, reaction.sender);
      }
    }
    final history = _history[eventId];
    if (history == null) return;
    // Parked edits arrived before we knew the author's identity. Filter
    // the whole set once so a foreign edit cannot win after a redaction.
    history.candidates.removeWhere((edit) {
      if (edit.sender == item.sender) return false;
      _edits.remove(edit.id);
      return true;
    });
    if (history.candidates.isEmpty) {
      _history.remove(eventId);
    } else {
      _showVersion(item, history);
    }
  }

  void _addEdit(
    String id,
    String target,
    String sender,
    int timestamp,
    Map<String, dynamic> replacement,
  ) {
    final item = this[target];
    // Keep the previous lower timestamp bound for eligible replacements.
    if (timestamp < -1 || _pendingRedactions.contains(target)) return;
    if (item == null) {
      if (_events.containsKey(target)) return;
    } else if (item.kind == MatrixItemKind.redacted || item.sender != sender) {
      return;
    }
    final edit = _edits[id] = (
      id: id,
      target: target,
      sender: sender,
      timestamp: timestamp,
      order: _events.length,
      content: _parse(replacement, isReply: _replyTarget(replacement) != null),
    );
    final history = _history.putIfAbsent(target, _EditHistory.new);
    history.candidates.add(edit);
    if (item != null && history.candidates.last.id == id) {
      _showVersion(item, history);
    }
  }

  void _removeEdit(_Edit edit) {
    final history = _history[edit.target]!;
    final visible = history.candidates.last.id == edit.id;
    history.candidates.remove(edit);
    if (history.candidates.isEmpty) _history.remove(edit.target);
    final item = this[edit.target];
    if (visible && item != null) _showVersion(item, history);
  }

  void _showVersion(MatrixTimelineItem item, _EditHistory history) {
    _searchRevision++;
    final wasMembership = item.kind == MatrixItemKind.membership;
    history.original ??= item._content;
    item.edited = history.candidates.isNotEmpty;
    item._content = item.edited
        ? history.candidates.last.content
        : history.original!;
    if (wasMembership != (item.kind == MatrixItemKind.membership)) {
      _membershipLayout = Object();
      _previewPosition = null;
    }
  }

  void _discardEdits(String target) {
    final history = _history.remove(target);
    if (history == null) return;
    for (final edit in history.candidates) {
      _edits.remove(edit.id);
    }
  }

  void _applyReaction(
    MatrixTimelineItem item,
    String id,
    String key,
    String sender,
  ) {
    if (item.kind == MatrixItemKind.redacted) return;
    final group = (item.eventId, key, sender);
    final events = _reactionGroups.putIfAbsent(
      group,
      LinkedList<_Reaction>.new,
    );
    if (events.isEmpty) item.reactions.putIfAbsent(key, () => {}).add(sender);
    final reaction = _reactions[id] = _Reaction(id, group);
    events.add(reaction);
  }

  void _redact(String targetId) {
    _discardEdits(targetId);
    final item = this[targetId];
    if (item != null) {
      if (item.kind == MatrixItemKind.redacted) return;
      if (item.kind == MatrixItemKind.membership) {
        _membershipLayout = Object();
        _previewPosition = null;
      }
      _searchRevision++;
      item._contentRevision++;
      final root = item._threadRoot;
      item._threadRoot = null;
      if (root != null) {
        final thread = _threads[root]!.._remove();
        if (thread.count == 0) _threads.remove(root);
      }
      item
        ..kind = MatrixItemKind.redacted
        ..edited = false
        ..body = ''
        ..media = null
        ..fileName = null
        ..mimeType = null
        ..sizeBytes = null
        ..replyToEventId = null;
      item.reactions.forEach((key, senders) {
        for (final sender in senders) {
          final events = _reactionGroups.remove((targetId, key, sender));
          if (events == null) continue;
          for (final event in events) {
            _reactions.remove(event.id);
          }
        }
      });
      item.reactions.clear();
      return;
    }
    final edit = _edits.remove(targetId);
    if (edit != null) {
      _removeEdit(edit);
      return;
    }
    final reaction = _reactions.remove(targetId);
    if (reaction != null) {
      final events = reaction.list!;
      reaction.unlink();
      if (events.isNotEmpty) return;
      _reactionGroups.remove(reaction.group);
      final (itemId, key, sender) = reaction.group;
      final reactions = this[itemId]?.reactions;
      final senders = reactions?[key];
      senders?.remove(sender);
      if (senders?.isEmpty == true) reactions?.remove(key);
      return;
    }
    _pendingReactions.remove(targetId);
    _pendingRedactions.add(targetId);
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
    item._sticker = type == 'm.sticker';
    if (content is! Map<String, dynamic> || content.isEmpty) {
      // A redacted message keeps its id but loses its content.
      item.kind = MatrixItemKind.redacted;
      return item;
    }
    final reply = _replyTarget(content);
    final relation = content['m.relates_to'];
    if (relation is Map && relation.containsKey('rel_type')) {
      item._hasRelation = true;
      final root = relation['event_id'];
      if (relation['rel_type'] == 'm.thread' &&
          root is String &&
          MatrixTimelineItem._threadId(root) &&
          MatrixTimelineItem._threadId(eventId) &&
          root != eventId) {
        item._threadRoot = root;
      }
    }
    final fallback =
        item.threadRoot != null &&
        relation is Map &&
        relation['is_falling_back'] == true;
    item
      ..replyToEventId = fallback ? null : reply
      .._content = _parse(
        content,
        isReply: reply != null,
        sticker: type == 'm.sticker',
      );
    return item;
  }

  static String? _replyTarget(Map<String, dynamic> content) {
    final relation = content['m.relates_to'];
    final reply = relation is Map ? relation['m.in_reply_to'] : null;
    final target = reply is Map ? reply['event_id'] : null;
    return target is String && target.trim().isNotEmpty ? target : null;
  }

  static _Content _parse(
    Map<String, dynamic> content, {
    required bool isReply,
    bool sticker = false,
  }) {
    final text = content['body'];
    // Only a reply carries the quoted fallback; a message that merely
    // starts with a quote keeps it.
    final body = text is! String
        ? ''
        : isReply
        ? _stripReplyFallback(text)
        : text;
    final msgtype = sticker ? 'm.image' : content['msgtype'];
    final kind = switch (msgtype) {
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
    final media = file is Map<String, dynamic>
        ? Map<String, dynamic>.unmodifiable({'file': _snapshotFile(file)})
        : url is String
        ? Map<String, dynamic>.unmodifiable({'url': url})
        : null;
    final info = content['info'];
    final mime = info is Map<String, dynamic> ? info['mimetype'] : null;
    final size = info is Map<String, dynamic> ? info['size'] : null;
    final fileName = content['filename'];
    return (
      kind: kind,
      body: body,
      media: media,
      mimeType: mime is String ? mime : null,
      sizeBytes: size is num && size.isFinite && size >= 0
          ? size.toInt()
          : null,
      fileName: fileName is String
          ? fileName
          : media != null
          ? body
          : null,
    );
  }

  // Encrypted attachments may be restored much later. Detach the download
  // descriptor and its nested key and hash fields from the input event.
  static Map<String, dynamic> _snapshotFile(Map<String, dynamic> file) {
    final key = file['key'];
    final hashes = file['hashes'];
    return Map<String, dynamic>.unmodifiable({
      ...file,
      if (key is Map<String, dynamic>)
        'key': Map<String, dynamic>.unmodifiable({
          ...key,
          if (key['key_ops'] case final List ops)
            'key_ops': List.unmodifiable(ops),
        }),
      if (hashes is Map<String, dynamic>)
        'hashes': Map<String, dynamic>.unmodifiable(hashes),
    });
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
      _origin = _timeline.oldestPosition,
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

  int _end(int row) {
    RangeError.checkValidIndex(row, this, 'row', length);
    return _ends?.elementAt(row) ?? row - _older;
  }

  MatrixTimelineItem operator [](int row) => _timeline.atPosition(_end(row));

  /// Resolve an exact, displayed event without scanning a room or treating
  /// a hidden or collapsed membership as a neighbouring message.
  int? rowForPosition(int position) {
    if (position < -_older || position >= _newer) return null;
    final row = _lowerBound(position);
    return row < length && _end(row) == position ? row : null;
  }

  /// Follow a mounted row as sync shifts its list index. A group uses its
  /// original anchor even when new membership events extend either end.
  int? rowForAnchor(MatrixTimelineItem anchor) {
    final position = anchor._position;
    if (position < -_older ||
        position >= _newer ||
        !identical(anchor, _timeline.atPosition(position))) {
      return null;
    }
    if (anchor.kind != MatrixItemKind.membership) {
      return rowForPosition(position);
    }
    if (!_showMembership) return null;
    final row = _lowerBound(position);
    if (row >= length || this[row].kind != MatrixItemKind.membership) {
      return null;
    }
    return identical(membershipAt(row).anchor, anchor) ? row : null;
  }

  /// Resolve an exact receipt in event order, even after pagination.
  /// Hidden membership rows can be skipped in one binary search.
  MatrixTimelineItem? firstUnreadAfter(String eventId, String owner) {
    final start = _timeline._events[eventId]?._after;
    if (start == null || start < -_older || start >= _newer) return null;
    for (var row = _lowerBound(start); row < length; row++) {
      final item = this[row];
      if (item.sender != owner &&
          item.kind != MatrixItemKind.redacted &&
          item.kind != MatrixItemKind.membership) {
        return item;
      }
    }
    return null;
  }

  int _lowerBound(int position) {
    final ends = _ends;
    if (ends == null) return position + _older;
    var low = 0;
    var high = ends.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      final end = ends.elementAt(mid);
      if (end == position) return mid;
      if (end < position) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  /// Lazy and fixed to the group as drawn. A collapsed summary only needs
  /// the first two names, even if a large room had thousands of changes.
  ({MatrixTimelineItem anchor, Iterable<MatrixTimelineItem> items})
  membershipAt(int row) {
    final end = _end(row);
    if (!_showMembership ||
        _timeline.atPosition(end).kind != MatrixItemKind.membership) {
      throw StateError('Expected a membership row');
    }
    final start = row == 0 ? -_older : _end(row - 1) + 1;
    // Keep the same expansion key when either end of this run grows.
    // Its member nearest the original page stays in place.
    return (
      anchor: _timeline.atPosition(_origin.clamp(start, end).toInt()),
      items: Iterable.generate(
        end - start + 1,
        (i) => _timeline.atPosition(start + i),
      ),
    );
  }

  void _refresh() {
    final older = _timeline._older.length;
    final newer = _timeline._newer.length;
    final ends = _ends;
    if (ends != null) {
      for (var i = _newer; i < newer; i++) {
        if (_timeline.atPosition(i).kind == MatrixItemKind.membership) {
          if (!_showMembership) continue;
          if (ends.isNotEmpty &&
              _timeline.atPosition(ends.last).kind ==
                  MatrixItemKind.membership) {
            ends.removeLast();
          }
        }
        ends.addLast(i);
      }
      for (var i = -_older - 1; i >= -older; i--) {
        if (_timeline.atPosition(i).kind == MatrixItemKind.membership &&
            (!_showMembership ||
                ends.isNotEmpty &&
                    _timeline.atPosition(ends.first).kind ==
                        MatrixItemKind.membership)) {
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

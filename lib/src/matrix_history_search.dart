import 'conversation_search.dart';
import 'matrix_timeline.dart';

/// Hold only a reference to the current visible item. A redaction, edit or
/// replaced timeline immediately invalidates the search result.
final class MatrixHistoryMatch {
  MatrixHistoryMatch._(this.item, this.position, {this.firstUnread = false})
    : revision = item.contentRevision;

  /// Unread encrypted placeholders still mark the opening position even
  /// though they have no searchable text.
  static MatrixHistoryMatch? unread(
    MatrixTimeline timeline,
    MatrixTimelineRows rows,
    String readThrough,
    String owner,
  ) {
    final item = rows.firstUnreadAfter(readThrough, owner);
    if (item == null || !identical(timeline[item.eventId], item)) return null;
    return MatrixHistoryMatch._(
      item,
      timeline.positionOf(item.eventId)!,
      firstUnread: true,
    );
  }

  /// Anchor an already visible reply or its target without searching the
  /// room, requesting a page, or accepting a row from an older timeline.
  static MatrixHistoryMatch? loaded(
    MatrixTimeline timeline,
    MatrixTimelineItem item,
  ) {
    final position = timeline.positionOf(item.eventId);
    if (position == null ||
        position < timeline.oldestPosition ||
        position > timeline.newestPosition ||
        !identical(timeline.atPosition(position), item) ||
        !_searchable(item)) {
      return null;
    }
    return MatrixHistoryMatch._(item, position);
  }

  final MatrixTimelineItem item;
  final int position;
  final int revision;
  final bool firstUnread;

  bool current(MatrixTimeline timeline) =>
      identical(item, timeline[item.eventId]) &&
      item.contentRevision == revision &&
      (firstUnread || _searchable(item));

  /// Available surrounding messages. Never initiate media or history reads.
  Iterable<MatrixTimelineItem> context(MatrixTimeline timeline) sync* {
    if (!current(timeline)) return;
    for (var i = position - 3; i <= position + 3; i++) {
      if (i < timeline.oldestPosition || i > timeline.newestPosition) continue;
      final row = timeline.atPosition(i);
      if (_searchable(row)) yield row;
    }
  }
}

bool _searchable(MatrixTimelineItem row) => switch (row.kind) {
  MatrixItemKind.membership ||
  MatrixItemKind.redacted ||
  MatrixItemKind.undecryptable ||
  MatrixItemKind.unsupported => false,
  _ => true,
};

/// Browse local messages and attachment metadata without opening media.
enum MatrixHistoryFilter {
  all(null),
  pinned(null),
  files(MatrixItemKind.file),
  photos(MatrixItemKind.image),
  videos(MatrixItemKind.video),
  audio(MatrixItemKind.audio);

  const MatrixHistoryFilter(this.kind);
  final MatrixItemKind? kind;

  bool accepts(MatrixTimelineItem item) => kind == null
      ? _searchable(item)
      : item.kind == kind && item.media != null;
}

/// Newest first. Reuse an unchanged scan when sync extends the room or
/// another page of history arrives. A corrected message forces a fresh pass.
final class MatrixHistorySearch {
  MatrixHistorySearch._(
    this.timeline,
    this.query,
    this.filter,
    this._limit,
    this._pins,
  ) : _first = timeline.oldestPosition,
      _last = timeline.newestPosition,
      _revision = timeline.searchRevision;

  final MatrixTimeline timeline;
  final String query;
  final MatrixHistoryFilter filter;
  final Set<String>? _pins;
  final int _limit;
  final int _first;
  final int _last;
  final int _revision;

  final _hits = <MatrixHistoryMatch>[];
  Iterable<MatrixHistoryMatch> get hits => _hits.take(_limit);
  bool get more => _hits.length > _limit;
  int get length => more ? _limit : _hits.length;
  MatrixHistoryMatch operator [](int index) {
    RangeError.checkValidIndex(index, this, 'index', length);
    return _hits[index];
  }

  bool get contentCurrent => _revision == timeline.searchRevision;
  bool get upToDate =>
      contentCurrent &&
      _first == timeline.oldestPosition &&
      _last == timeline.newestPosition;

  static Future<MatrixHistorySearch?> scan(
    MatrixTimeline timeline,
    String query, {
    required bool Function() current,
    required Future<void> Function() yieldFrame,
    MatrixHistorySearch? previous,
    MatrixHistoryFilter filter = MatrixHistoryFilter.all,
    Set<String>? pinnedEventIds,
    int limit = 80,
  }) async {
    final text = query.trim().toLowerCase();
    final pins = filter == MatrixHistoryFilter.pinned ? pinnedEventIds : null;
    if ((text.isEmpty && filter == MatrixHistoryFilter.all) ||
        (filter == MatrixHistoryFilter.pinned && pins == null) ||
        !current() ||
        limit <= 0) {
      return null;
    }
    final result = MatrixHistorySearch._(timeline, text, filter, limit, pins);
    final reuse =
        previous != null &&
        identical(timeline, previous.timeline) &&
        previous.query == text &&
        previous.filter == filter &&
        identical(previous._pins, pins) &&
        previous._limit <= limit &&
        previous._revision == result._revision;
    if (reuse && previous._limit == limit && previous.upToDate) return previous;

    final budget = Stopwatch()..start();
    final engine = text.isEmpty
        ? null
        : ConversationSearch(text.split(RegExp(r'\s+')));
    final positions = <int>[];
    // The SDK supplies a bounded snapshot of event IDs. Resolve those
    // against the local index, even for a room with years of loaded pages.
    final pinned = pins == null
        ? null
        : (<int>[for (final id in pins) ?timeline.positionOf(id)]..sort());

    void flush() {
      if (positions.isEmpty) return;
      var mask = engine!.take();
      for (var i = 0; mask != 0 && !result.more; i++, mask >>= 1) {
        final position = positions[i];
        if (mask.isEven || result._hits.lastOrNull?.position == position) {
          continue;
        }
        result._hits.add(
          MatrixHistoryMatch._(timeline.atPosition(position), position),
        );
      }
      positions.clear();
    }

    void add(String? value, int position) {
      if (value == null || value.isEmpty || result.more) return;
      engine!.add(value);
      positions.add(position);
      if (engine.full) flush();
    }

    Future<bool> range(int start, int end) async {
      final newest = pinned == null ? start : pinned.length - 1;
      final oldest = pinned == null ? end : 0;
      for (var row = newest; row >= oldest && !result.more; row--) {
        final i = pinned?[row] ?? row;
        if (i > start) continue;
        if (i < end) break;
        final item = timeline.atPosition(i);
        if (filter.accepts(item)) {
          if (engine == null) {
            result._hits.add(MatrixHistoryMatch._(item, i));
          } else {
            add(item.body, i);
            if (item.fileName != item.body) add(item.fileName, i);
            add(item.sender, i);
          }
        }
        if (budget.elapsedMicroseconds >= 2000) {
          flush();
          await yieldFrame();
          if (!current() || timeline.searchRevision != result._revision) {
            return false;
          }
          budget.reset();
        }
      }
      flush();
      return current() && timeline.searchRevision == result._revision;
    }

    try {
      if (reuse) {
        if (!await range(result._last, previous._last + 1)) return null;
        for (final hit in previous._hits) {
          if (result.more) break;
          result._hits.add(hit);
        }
        // A full page stopped at its first unseen match. Resume just past
        // that event, even if sync extended either end in the meantime.
        final scannedThrough = previous.more
            ? previous._hits.last.position
            : previous._first;
        if (!await range(scannedThrough - 1, result._first)) return null;
      } else if (!await range(result._last, result._first)) {
        return null;
      }
      return current() && timeline.searchRevision == result._revision
          ? result
          : null;
    } finally {
      engine?.dispose();
    }
  }
}

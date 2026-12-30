import 'conversation_search.dart';
import 'matrix_timeline.dart';

/// Hold only a reference to the current visible item. A redaction, edit or
/// replaced timeline immediately invalidates the search result.
final class MatrixHistoryMatch {
  MatrixHistoryMatch._(this.item, this.position)
    : revision = item.contentRevision;

  final MatrixTimelineItem item;
  final int position;
  final int revision;

  bool current(MatrixTimeline timeline) =>
      identical(item, timeline[item.eventId]) &&
      item.contentRevision == revision &&
      _searchable(item);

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

/// Newest first. Reuse an unchanged scan when sync extends the room or
/// another page of history arrives. A corrected message forces a fresh pass.
final class MatrixHistorySearch {
  MatrixHistorySearch._(this.timeline, this.query, this._limit)
    : _first = timeline.oldestPosition,
      _last = timeline.newestPosition,
      _revision = timeline.searchRevision;

  final MatrixTimeline timeline;
  final String query;
  final int _limit;
  final int _first;
  final int _last;
  final int _revision;

  final _hits = <MatrixHistoryMatch>[];
  Iterable<MatrixHistoryMatch> get hits => _hits.take(_limit);
  bool get more => _hits.length > _limit;
  bool get upToDate =>
      _revision == timeline.searchRevision &&
      _first == timeline.oldestPosition &&
      _last == timeline.newestPosition;

  static Future<MatrixHistorySearch?> scan(
    MatrixTimeline timeline,
    String query, {
    required bool Function() current,
    required Future<void> Function() yieldFrame,
    MatrixHistorySearch? previous,
    int limit = 80,
  }) async {
    final text = query.trim().toLowerCase();
    if (text.isEmpty || !current() || limit <= 0) return null;
    final result = MatrixHistorySearch._(timeline, text, limit);
    final reuse =
        previous != null &&
        identical(timeline, previous.timeline) &&
        previous.query == text &&
        previous._limit <= limit &&
        previous._revision == result._revision;
    if (reuse && previous._limit == limit && previous.upToDate) return previous;

    final budget = Stopwatch()..start();
    final engine = ConversationSearch(text.split(RegExp(r'\s+')));
    final positions = <int>[];

    void flush() {
      if (positions.isEmpty) return;
      var mask = engine.take();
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
      engine.add(value);
      positions.add(position);
      if (engine.full) flush();
    }

    Future<bool> range(int start, int end) async {
      for (var i = start; i >= end && !result.more; i--) {
        final item = timeline.atPosition(i);
        if (_searchable(item)) {
          add(item.body, i);
          if (item.fileName != item.body) add(item.fileName, i);
          add(item.sender, i);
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
      engine.dispose();
    }
  }
}

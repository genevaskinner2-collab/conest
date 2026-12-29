part of 'matrix_timeline.dart';

/// Only thread children need an index. New sync events append and history
/// pages prepend in server order, independently of sender timestamps.
final class MatrixThread {
  MatrixThread._();

  final _items = ListQueue<MatrixTimelineItem>(2);
  int _count = 0;
  int get count => _count;
  int get slots => _items.length;
  MatrixTimelineItem? get latest => _items.lastOrNull;

  MatrixTimelineItem? at(int index) {
    if (index < 0 || index >= slots) return null;
    final item = _items.elementAt(index);
    return item.threadRoot == null ? null : item;
  }

  void _add(MatrixTimelineItem item, bool older) {
    if (older) {
      _items.addFirst(item);
    } else {
      _items.addLast(item);
    }
    _count++;
  }

  // A redacted child immediately loses its relationship. Compact sparse
  // slots in batches to avoid rescanning long threads for each redaction.
  void _remove() {
    _count--;
    while (_items.isNotEmpty && _items.last.threadRoot == null) {
      _items.removeLast();
    }
    if (_count * 2 <= _items.length) {
      _items.removeWhere((item) => item.threadRoot == null);
    }
  }
}

/// One explicit UI selection. Both ends are bound to their loaded room
/// objects and revisions, including while a retry waits for connectivity.
final class MatrixThreadReply {
  MatrixThreadReply._(this.root, this.target, this.fallback)
    : _rootRevision = root.contentRevision,
      _targetRevision = target.contentRevision;

  final MatrixTimelineItem root;
  final MatrixTimelineItem target;
  final bool fallback;
  final int _rootRevision;
  final int _targetRevision;

  /// A plain send falls back to the last known event for older readers.
  /// Quoting a specific child always keeps that exact target.
  static MatrixThreadReply? select(
    MatrixTimeline timeline,
    MatrixTimelineItem item,
  ) {
    if (!identical(timeline[item.eventId], item)) return null;
    final id = item.threadRoot;
    final root = id == null ? item : timeline[id];
    if (root == null || !root.canStartThread) return null;
    final target = id == null
        ? timeline.thread(root.eventId)?.latest ?? root
        : item;
    return MatrixThreadReply._(root, target, id == null);
  }

  bool current(MatrixTimeline? timeline) =>
      identical(timeline?[root.eventId], root) &&
      identical(timeline?[target.eventId], target) &&
      root.canStartThread &&
      root.contentRevision == _rootRevision &&
      target.contentRevision == _targetRevision &&
      (identical(target, root) || target.threadRoot == root.eventId);
}

import 'verified_blocks.dart';

/// One verified bitmap at a serialized partial-file flush. Publishing this
/// image in the encrypted vault is a separate durability boundary.
final class FlushedBlocks {
  FlushedBlocks._(this._turn, this.indices, this.bytes, this._at);

  final Object _turn;
  final DateTime _at;
  final List<int> indices;
  final int bytes;
}

/// File writes may finish while another checkpoint is being published.
/// Only authenticated, still-authorized ranges enter this journal. A failed
/// flush or save never discharges the outstanding byte or time budget.
final class AttachmentCheckpoints {
  AttachmentCheckpoints({
    required int count,
    required int sizeBytes,
    required int blockBytes,
    Iterable<int> restored = const [],
    DateTime Function()? now,
  }) : received = VerifiedBlocks(count, restored),
       _sizeBytes = sizeBytes,
       _blockBytes = blockBytes,
       _now = now ?? DateTime.now {
    final last = count - 1;
    final hasTail = received.contains(last);
    final full = received.length - (hasTail ? 1 : 0);
    final tail = hasTail
        ? (sizeBytes - last * blockBytes).clamp(0, blockBytes)
        : 0;
    _receivedBytes = _savedBytes = (full * blockBytes + tail).clamp(
      0,
      sizeBytes,
    );
    _boundary = _now();
  }

  static const byteLimit = 8 * 1024 * 1024;
  static const interval = Duration(seconds: 2);

  final VerifiedBlocks received;
  final int _sizeBytes;
  final int _blockBytes;
  final DateTime Function() _now;
  Object _turn = Object();
  late DateTime _boundary;
  late int _receivedBytes;
  late int _savedBytes;
  int get receivedBytes => _receivedBytes;
  int get savedBytes => _savedBytes;
  bool get dirty => _receivedBytes > _savedBytes;

  /// A frozen or reversed clock must not extend a timer beyond one normal
  /// interval. The timer callback itself forces a save of any dirty range.
  Duration? get dueIn {
    if (!dirty) return null;
    if (_receivedBytes - _savedBytes >= byteLimit) return Duration.zero;
    final elapsed = _now().difference(_boundary);
    if (elapsed.isNegative) return interval;
    return elapsed >= interval ? Duration.zero : interval - elapsed;
  }

  bool record(int index, int length) {
    if (length <= 0 ||
        index < 0 ||
        index >= 16384 ||
        _blockBytes <= 0 ||
        length != (_sizeBytes - index * _blockBytes).clamp(0, _blockBytes) ||
        !received.add(index)) {
      return false;
    }
    _receivedBytes += length;
    return true;
  }

  /// Called inside the file's serial queue. The flush covers writes queued
  /// ahead of it. Sample before releasing that queue to the next write.
  Future<FlushedBlocks?> flush(Future<void> Function() sync) async {
    final turn = _turn;
    await sync();
    if (!identical(turn, _turn) || !dirty) return null;
    return FlushedBlocks._(turn, received.snapshot(), _receivedBytes, _now());
  }

  bool current(FlushedBlocks image) =>
      identical(_turn, image._turn) && image.bytes > _savedBytes;

  /// Call only after a successful vault save that contains [image].
  /// Later writes keep their original deadline while the save is pending.
  void published(FlushedBlocks image) {
    if (!current(image)) return;
    _savedBytes = image.bytes;
    _boundary = image._at;
  }

  void clear() {
    _turn = Object();
    received.clear();
    _receivedBytes = _savedBytes = 0;
    _boundary = _now();
  }
}

import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;
import 'verified_blocks.dart';

typedef _CoverageNative = Int64 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Coverage = int Function(int, int, int, int, int);
typedef _DelayNative = Int64 Function(Int64, Int64, Int64);
typedef _Delay = int Function(int, int, int);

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
    final restoredBytes = _coverage(count, sizeBytes, blockBytes, received);
    _validLayout = restoredBytes >= 0;
    if (!_validLayout) received.clear();
    _receivedBytes = _savedBytes = _validLayout ? restoredBytes : 0;
    _boundary = _now();
  }

  static const byteLimit = 8 * 1024 * 1024;
  static const interval = Duration(seconds: 2);

  static final _native = _load();
  static bool get isNative => _native != null;

  static ({_Coverage coverage, _Delay delay})? _load() {
    const coverageName = 'conest_transfer_coverage_v1';
    const delayName = 'conest_transfer_checkpoint_us_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(coverageName) ||
          !library.providesSymbol(delayName)) {
        return null;
      }
      final coverage = library.lookupFunction<_CoverageNative, _Coverage>(
        coverageName,
        isLeaf: true,
      );
      final delay = library.lookupFunction<_DelayNative, _Delay>(
        delayName,
        isLeaf: true,
      );
      if (coverage(131081, 131072, 2, 1, 1) != 9 ||
          coverage(131081, 131072, 2, 1, 0) != 131072 ||
          coverage(131081, 131072, 1, 1, 1) != -1 ||
          delay(1, 1, 0) != -1 ||
          delay(1, 0, -1) != interval.inMicroseconds ||
          delay(byteLimit, 1, interval.inMicroseconds - 1) != 1 ||
          delay(byteLimit, 0, 0) != 0) {
        throw StateError('Attachment checkpoint ABI mismatch');
      }
      return (coverage: coverage, delay: delay);
    }
    return null;
  }

  /// Bytes held by the distinct blocks. When the short tail arrived
  /// first, a count-based fraction can substantially overstate progress.
  static int coveredBytes({
    required int count,
    required int sizeBytes,
    required int blockBytes,
    required VerifiedBlocks received,
  }) {
    final bytes = _coverage(count, sizeBytes, blockBytes, received);
    return bytes < 0 ? 0 : bytes;
  }

  static int _coverage(int count, int size, int block, VerifiedBlocks bitmap) {
    final covered = bitmap.length;
    final tail = bitmap.contains(count - 1);
    final native = _native;
    if (native != null) {
      final value = native.coverage(size, block, count, covered, tail ? 1 : 0);
      return value > size ? -1 : value;
    }
    if (count < 1 ||
        count > 16384 ||
        block < 1 ||
        block > 4 * 1024 * 1024 ||
        size <= (count - 1) * block ||
        size > count * block ||
        covered > count ||
        (covered == count && !tail)) {
      return -1;
    }
    final full = covered - (tail ? 1 : 0);
    return full * block + (tail ? size - (count - 1) * block : 0);
  }

  final VerifiedBlocks received;
  final int _sizeBytes;
  final int _blockBytes;
  final DateTime Function() _now;
  late final bool _validLayout;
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
    final elapsed = _now().difference(_boundary);
    final delay = _native?.delay(
      _receivedBytes,
      _savedBytes,
      elapsed.inMicroseconds,
    );
    if (delay != null) {
      if (delay < 0 || delay > interval.inMicroseconds) {
        throw StateError('Invalid attachment checkpoint deadline');
      }
      return Duration(microseconds: delay);
    }
    if (_receivedBytes - _savedBytes >= byteLimit) return Duration.zero;
    if (elapsed.isNegative) return interval;
    return elapsed >= interval ? Duration.zero : interval - elapsed;
  }

  bool record(int index, int length) {
    if (!_validLayout ||
        length <= 0 ||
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

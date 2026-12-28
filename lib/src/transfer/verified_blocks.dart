import 'dart:typed_data';

/// Verified inbound ranges. One bit per block, plus one bit per word with
/// a gap. A stalled request for block zero cannot force a scan of all the
/// blocks already written after it. Requests are never marked as verified.
final class VerifiedBlocks {
  VerifiedBlocks(int count, Iterable<int> restored)
    : _count = count > 0 && count <= _maxCount ? count : 0 {
    _words = Uint32List((_count + 31) >> 5);
    _gaps = Uint32List((_words.length + 31) >> 5);
    clear();
    for (final index in restored) {
      add(index);
    }
  }

  // Match the descriptor admission limit. Never size a bitmap from an
  // unvalidated legacy journal or let an invalid index fill the last gap.
  static const _maxCount = 16384;
  final int _count;
  late final Uint32List _words;
  late final Uint32List _gaps;
  int _length = 0;
  int get length => _length;
  bool get isEmpty => _length == 0;
  bool get isNotEmpty => _length != 0;

  void clear() {
    _length = 0;
    _words.fillRange(0, _words.length, 0);
    _gaps.fillRange(0, _gaps.length, 0xffffffff);
    final tail = _words.length & 31;
    if (tail != 0) _gaps.last = (1 << tail) - 1;
  }

  bool contains(int index) =>
      index >= 0 &&
      index < _count &&
      (_words[index >> 5] & 1 << (index & 31)) != 0;

  bool add(int index) {
    if (index < 0 || index >= _count) return false;
    final word = index >> 5;
    final bit = 1 << (index & 31);
    if (_words[word] & bit != 0) return false;
    _words[word] |= bit;
    _length++;
    if (_words[word] == 0xffffffff) {
      _gaps[word >> 5] &= ~(1 << (word & 31));
    }
    return true;
  }

  /// Lowest missing index in the current request window. Removing a failed
  /// request makes it eligible immediately, even behind a newer request.
  int nextMissing([Set<int> requested = const {}]) {
    if (_length == _count) return -1;
    for (var group = 0; group < _gaps.length; group++) {
      var gaps = _gaps[group];
      while (gaps != 0) {
        final word = (group << 5) + _firstBit(gaps);
        gaps &= gaps - 1;
        var missing = _words[word] ^ 0xffffffff;
        while (missing != 0) {
          final index = (word << 5) + _firstBit(missing);
          if (index >= _count) return -1;
          if (!requested.contains(index)) return index;
          missing &= missing - 1;
        }
      }
    }
    return -1;
  }

  /// Capture the exact ascending ranges before any asynchronous flush.
  /// Later writes or a reset must not change the checkpoint in progress.
  List<int> snapshot() {
    final indices = List<int>.filled(_length, 0);
    var offset = 0;
    for (var word = 0; word < _words.length; word++) {
      var verified = _words[word];
      while (verified != 0) {
        indices[offset++] = (word << 5) + _firstBit(verified);
        verified &= verified - 1;
      }
    }
    return indices;
  }

  static int _firstBit(int bits) => (bits & -bits).bitLength - 1;
}

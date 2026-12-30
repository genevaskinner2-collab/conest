import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native = Int32 Function(Pointer<Uint32>, UintPtr);
typedef _Select = int Function(Pointer<Uint32>, int);
typedef _ReplayNative = Int32 Function(Uint32);
typedef _Replay = int Function(int);

enum SiblingReplayAction { discard, park, wait, dispatch }

/// Bound envelopes waiting for a signed sibling introduction. Only local
/// group ordinals and UTF-8 byte lengths cross the native boundary.
abstract final class GroupAdmissionQueue {
  static const envelopeBytes = 64 * 1024;
  static const _batch = 1 << 15;
  static final _select = _load();

  static bool get isNative => _select != null;

  static final _plan = _loadReplay();
  static bool get isReplayNative => _plan != null;

  static _Replay? _loadReplay() {
    const symbol = 'conest_group_sibling_replay_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_ReplayNative, _Replay>(
        symbol,
        isLeaf: true,
      );
      if (call(4) != 1 ||
          call(13) != 2 ||
          call(5) != 3 ||
          call(7) != 0 ||
          call(21) != -1) {
        throw StateError('Sibling replay ABI mismatch.');
      }
      return call;
    }
    return null;
  }

  static SiblingReplayAction replay({
    required bool member,
    required bool removed,
    required bool aligned,
    required bool busy,
  }) {
    final plan = _plan;
    if (plan != null) {
      final action = plan(
        (member ? 1 : 0) |
            (removed ? 2 : 0) |
            (aligned ? 4 : 0) |
            (busy ? 8 : 0),
      );
      return SiblingReplayAction.values[action];
    }
    if (removed || !aligned) return SiblingReplayAction.discard;
    if (!member) return SiblingReplayAction.park;
    return busy ? SiblingReplayAction.wait : SiblingReplayAction.dispatch;
  }

  static _Select? _load() {
    const symbol = 'conest_group_pending_envelopes_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_Native, _Select>(symbol);
      final frame = calloc<Uint32>(3);
      try {
        frame[1] = frame[2] = envelopeBytes;
        if (call(frame, 3) != -1) {
          throw StateError('Invalid pending group envelope accepted.');
        }
        frame[0] = 1;
        if (call(frame, 3) != 2 || frame[0] != 1 || frame[1] != 2) {
          throw StateError('Pending group envelope ABI mismatch.');
        }
      } finally {
        calloc.free(frame);
      }
      return call;
    }
    return null;
  }

  /// Input is oldest first after expiration and duplicate removal. An
  /// oversized new arrival never evicts a still-usable pending envelope.
  static List<T> retain<T>(
    List<T> rows,
    String Function(T) group,
    int Function(T) bytes,
  ) {
    int length(T row) {
      final size = bytes(row);
      if (size < 1 || size > envelopeBytes) {
        throw const FormatException('Invalid parked envelope size.');
      }
      return size;
    }

    if (rows.isEmpty) return <T>[];
    final call = rows.length > _batch ? null : _select;
    if (call == null) {
      final groups = <String, (int, int)>{};
      final kept = <T>[];
      var remaining = 512 * 1024;
      for (final row in rows.reversed) {
        final size = length(row);
        final id = group(row);
        final (count, used) = groups[id] ?? (0, 0);
        if (count >= 32 || used + size > 128 * 1024) {
          groups[id] = (32, used);
          continue;
        }
        if (remaining < size) {
          remaining = 0;
          continue;
        }
        groups[id] = (count + 1, used + size);
        remaining -= size;
        kept.add(row);
      }
      return kept.reversed.toList();
    }

    final words = calloc<Uint32>(rows.length);
    try {
      final groups = <String, int>{};
      for (final (index, row) in rows.indexed) {
        final id = group(row);
        final ordinal = groups[id] ??= groups.length;
        words[index] = (ordinal << 17) | length(row);
      }
      final count = call(words, rows.length);
      if (count <= 0 ||
          count > rows.length ||
          words[count - 1] != rows.length - 1) {
        throw StateError('Invalid pending group selection.');
      }
      final kept = <T>[];
      var last = -1;
      for (var i = 0; i < count; i++) {
        final index = words[i];
        if (index <= last || index >= rows.length) {
          throw StateError('Invalid pending group ordinal.');
        }
        kept.add(rows[index]);
        last = index;
      }
      return kept;
    } finally {
      calloc.free(words);
    }
  }
}

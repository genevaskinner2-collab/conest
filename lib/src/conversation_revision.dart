import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;
import 'sync/hybrid_clock.dart';

typedef _Native = Int64 Function(Uint8, Uint16, Int64, Int64, Int64);
typedef _Edit = int Function(int, int, int, int, int);

const _absent = -0x8000000000000000;
final _edit = _load();
bool get nativeEditsAvailable => _edit != null;

_Edit? _load() {
  const name = 'conest_conversation_edit_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Edit>(name, isLeaf: true);
    if (call(0, 259, 1000, 1000, -1) != 5 ||
        call(1, 257, 1000, 1000, -1) != -5 ||
        call(2, 387, 1000, 1000, -1) != 0 ||
        call(3, 385, _absent, _absent, -1) != 0) {
      throw StateError('Message edit ABI mismatch.');
    }
    return call;
  }
  return null;
}

/// Content facts for a direct edit, an incoming revision or an already
/// previewed forward. No message bodies or profile identifiers cross FFI.
final class BodyRevision {
  const BodyRevision({
    required this.present,
    required this.outbound,
    required this.deleted,
    required this.bound,
    required this.blank,
    required this.previous,
    this.canceled = false,
    this.pending = false,
    this.saved = false,
    this.sameBody = false,
  });

  final bool present, outbound, deleted, bound, blank;
  final bool canceled, pending, saved, sameBody;
  final DateTime? previous;

  int get _flags =>
      (present ? 1 : 0) |
      (outbound ? 2 : 0) |
      (deleted ? 4 : 0) |
      (canceled ? 8 : 0) |
      (pending ? 16 : 0) |
      (saved ? 32 : 0) |
      (blank ? 64 : 0) |
      (sameBody ? 128 : 0) |
      (bound ? 256 : 0);

  int get _prior => previous?.microsecondsSinceEpoch ?? _absent;

  ({HybridClock clock, bool publish}) local({
    required DateTime now,
    required String deviceId,
    required String? stored,
  }) {
    final stamp = HybridClock.parse(stored);
    final owned = stamp?.deviceId == deviceId ? stamp : null;
    if (deviceId.isEmpty || deviceId.length > 160) {
      throw ArgumentError.value(deviceId, 'deviceId');
    }
    final call = _edit;
    final code = call?.call(
      0,
      _flags,
      _prior,
      now.microsecondsSinceEpoch,
      owned?.milliseconds ?? -1,
    );
    if (code != null && code >= 0) {
      return (clock: HybridClock(code >> 1, deviceId), publish: code.isOdd);
    }
    if (code == -4 || (code == null && blank)) {
      throw ArgumentError('Edited message cannot be empty.');
    }
    if (code == -2 ||
        (code == null && (!present || !outbound || deleted || !bound))) {
      throw ArgumentError('Only your own messages can be edited.');
    }
    if (code == -3 || (code == null && canceled)) {
      throw ArgumentError('Canceled messages cannot be edited.');
    }
    if (code != null) throw StateError('Invalid native edit clock.');
    final at = previous;
    HybridClock? last;
    if (at != null && at.microsecondsSinceEpoch >= 0) {
      final ms = at.millisecondsSinceEpoch;
      if (owned != null && owned.milliseconds == ms && at.microsecond == 0) {
        if (owned.canAdvance) last = owned;
      } else if (ms <=
          now.millisecondsSinceEpoch + HybridClock.maxAhead.inMilliseconds) {
        final legacy = HybridClock(ms, '');
        if (legacy.canAdvance) last = legacy;
      }
    }
    return (
      clock: HybridClock.next(
        nowMilliseconds: now.millisecondsSinceEpoch,
        deviceId: deviceId,
        lastSeen: last,
      ),
      publish: !pending && !saved,
    );
  }

  bool incoming(DateTime offered) {
    final call = _edit;
    if (call != null) {
      return call(1, _flags, _prior, offered.microsecondsSinceEpoch, -1) == 0;
    }
    return present &&
        !outbound &&
        !deleted &&
        bound &&
        !blank &&
        offered.microsecondsSinceEpoch > _prior;
  }

  bool current(DateTime? expected, {required bool publish}) {
    final stamp = expected?.microsecondsSinceEpoch ?? _absent;
    final call = _edit;
    if (call != null) {
      return call(publish ? 2 : 3, _flags, _prior, stamp, -1) == 0;
    }
    return present &&
        bound &&
        !deleted &&
        !blank &&
        sameBody &&
        _prior == stamp &&
        (!publish ||
            (outbound && !pending && !saved && !canceled && expected != null));
  }
}

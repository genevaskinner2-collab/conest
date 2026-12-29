import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;
import '../transfer/own_device_sync_policy.dart' show SyncTraffic;

typedef _Native = Int64 Function(Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int);

enum SyncResume { keep, renew, discard }

enum _Kind {
  unknown,
  control,
  request,
  page,
  digest,
  wait,
  inventory,
  query,
  group,
  telegram,
}

/// Policy for a queued own-device event. Never passes plaintext, an
/// absolute timestamp or an account identifier to the native planner.
final class SyncOutbox {
  const SyncOutbox._(this._bits);
  final int _bits;

  SyncTraffic get traffic => SyncTraffic.values[_bits & 3];
  bool get dropPaused => _bits & 4 != 0;
  bool get dropUnconfirmed => _bits & 8 != 0;
  SyncResume get resume => SyncResume.values[(_bits >> 4) & 3];
  bool get expired => _bits & 64 != 0;
  Duration get retryDelay => Duration(seconds: _bits >> 7);

  static final _native = _bind();
  static bool get isNative => _native != null;
  static final _immediate = List<SyncOutbox?>.filled(_Kind.values.length, null);

  static _Plan? _bind() {
    const symbol = 'conest_sync_queue_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!lib.providesSymbol(symbol)) return null;
      final call = lib.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
      if (call(_Kind.page.index, 0, 0) != (5 << 7 | 13) ||
          call(_Kind.wait.index, 0, 31) != (30 << 7 | 32) ||
          call(_Kind.query.index, 1300000000000, 150) != (1800 << 7 | 94) ||
          call(-1, 0, 0) != -1) {
        throw StateError('Sync outbox ABI mismatch');
      }
      return call;
    }
    return null;
  }

  static SyncOutbox plan(
    Object? type, {
    Duration age = Duration.zero,
    int attempts = 0,
  }) {
    final kind = switch (type) {
      null => _Kind.unknown,
      'history_req' => _Kind.request,
      'history_page' => _Kind.page,
      'digest' => _Kind.digest,
      'history_wait' => _Kind.wait,
      'have' => _Kind.inventory,
      'have_q' => _Kind.query,
      'group_message' => _Kind.group,
      'tgx' => _Kind.telegram,
      _ => _Kind.control,
    };
    // Creation and every transport handoff only need the traffic/hold
    // policy. Reuse those immutable per-kind answers.
    if (age == Duration.zero && attempts == 0) {
      return _immediate[kind.index] ??= _plan(kind, 0, 0);
    }
    return _plan(kind, age.inMicroseconds, attempts < 0 ? 0 : attempts);
  }

  static SyncOutbox _plan(_Kind kind, int age, int attempts) {
    final native = _native;
    if (native == null) return _compatible(kind, age, attempts);
    final bits = native(kind.index, age, attempts);
    if (bits < 0 ||
        bits & 3 == 3 ||
        (bits >> 4) & 3 == 3 ||
        bits >> 7 < 5 ||
        bits >> 7 > 1800) {
      throw StateError('Invalid sync outbox decision');
    }
    return SyncOutbox._(bits);
  }

  // Compatibility with a library built before the queue planner.
  static SyncOutbox _compatible(_Kind kind, int age, int attempts) {
    final traffic = switch (kind) {
      _Kind.page ||
      _Kind.digest ||
      _Kind.request ||
      _Kind.unknown => SyncTraffic.bulk,
      _Kind.inventory || _Kind.query => SyncTraffic.files,
      _ => SyncTraffic.live,
    };
    final drop = kind == _Kind.page || traffic == SyncTraffic.files;
    final bulky = drop || kind == _Kind.group || kind == _Kind.telegram;
    final resume = kind == _Kind.wait
        ? SyncResume.discard
        : age > Duration.microsecondsPerHour
        ? SyncResume.renew
        : SyncResume.keep;
    final delay = attempts <= 1 ? 5 : 15 * (attempts - 29).clamp(1, 120);
    final expired = age > 14 * Duration.microsecondsPerDay;
    return SyncOutbox._(
      traffic.index |
          (drop ? 4 : 0) |
          (bulky ? 8 : 0) |
          resume.index << 4 |
          (expired ? 64 : 0) |
          delay << 7,
    );
  }
}

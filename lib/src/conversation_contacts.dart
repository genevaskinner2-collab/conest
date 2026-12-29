import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum PairingPhase { waiting, active, closed }

enum RemovalNotice { skip, repeat, prune }

typedef _PolicyNative = Int32 Function(Uint8, Uint8, Int64);
typedef _Policy = int Function(int, int, int);
typedef _NoticeNative = Int32 Function(Uint8, Int64, Int64, Int64);
typedef _Notice = int Function(int, int, int, int);
typedef _Contacts = ({_Policy policy, _Notice notice});
final _contacts = _load();

_Contacts? _load() {
  const life = 'conest_contact_lifecycle_v1';
  const notice = 'conest_contact_notice_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(life) || !library.providesSymbol(notice)) {
      return null;
    }
    final calls = (
      policy: library.lookupFunction<_PolicyNative, _Policy>(
        life,
        isLeaf: true,
      ),
      notice: library.lookupFunction<_NoticeNative, _Notice>(
        notice,
        isLeaf: true,
      ),
    );
    if (calls.policy(0, 144, 30000000) != 28 ||
        calls.policy(2, 8, 0) != 3 ||
        calls.policy(0, 48, 0) != 0 ||
        calls.notice(3, 10, 600000000, 10) != 1 ||
        calls.notice(3, 11, 600000000, 10) != 2) {
      throw StateError('Contact lifecycle ABI mismatch.');
    }
    return calls;
  }
  return null;
}

final class ContactLifecycle {
  const ContactLifecycle._(this._bits);
  final int _bits;
  bool get revive => _bits & 1 != 0;
  bool get restart => _bits & 2 != 0;
  bool get retry => _bits & 4 != 0;
  bool get acceptTraffic => _bits & 8 != 0;
  bool get archive => _bits & 16 != 0;

  static ContactLifecycle decide(
    PairingPhase phase, {
    required bool removed,
    required bool blocked,
    required bool own,
    bool pinned = false,
    bool current = false,
    bool retiredId = false,
    bool force = false,
    bool afterRevival = false,
    Duration? sinceAttempt,
  }) {
    final native = _contacts;
    if (native != null) {
      final flags =
          (removed ? 1 : 0) |
          (blocked ? 2 : 0) |
          (own ? 4 : 0) |
          (pinned ? 8 : 0) |
          (current ? 16 : 0) |
          (retiredId ? 32 : 0) |
          (force ? 64 : 0) |
          (afterRevival ? 128 : 0);
      final bits = native.policy(
        phase.index,
        flags,
        sinceAttempt?.inMicroseconds ?? 0x7fffffffffffffff,
      );
      if (bits < 0 || bits > 31) throw StateError('Invalid contact policy.');
      return ContactLifecycle._(bits);
    }
    final closed = phase == PairingPhase.closed;
    final open = !blocked && !removed;
    final waiting = open && phase == PairingPhase.waiting;
    final due =
        force ||
        sinceAttempt == null ||
        sinceAttempt >= const Duration(seconds: 30);
    return ContactLifecycle._(
      (!own && !blocked && pinned && (removed || closed) ? 1 : 0) |
          (open && closed ? 2 : 0) |
          (waiting && due ? 4 : 0) |
          (waiting && current && afterRevival ? 8 : 0) |
          (!own && !blocked && current && !retiredId ? 16 : 0),
    );
  }

  static RemovalNotice notice({
    required bool retained,
    required bool bound,
    required bool groupTraffic,
    required bool sharedControl,
    required Duration age,
    required Duration window,
    Duration? sinceReply,
  }) {
    final native = _contacts;
    if (native != null) {
      final flags =
          (retained ? 1 : 0) |
          (bound ? 2 : 0) |
          (groupTraffic ? 4 : 0) |
          (sharedControl ? 8 : 0);
      final code = native.notice(
        flags,
        age.inMicroseconds,
        sinceReply?.inMicroseconds ?? 0x7fffffffffffffff,
        window.inMicroseconds,
      );
      return RemovalNotice.values[code];
    }
    if (!retained) return RemovalNotice.skip;
    if (age > window) return RemovalNotice.prune;
    if (!bound ||
        groupTraffic ||
        sharedControl ||
        (sinceReply != null && sinceReply < const Duration(minutes: 10))) {
      return RemovalNotice.skip;
    }
    return RemovalNotice.repeat;
  }
}

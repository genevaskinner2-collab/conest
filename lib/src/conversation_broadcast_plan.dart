import 'dart:async';
import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _BatchNative = Int32 Function(Uint8, Uint32, Uint8);
typedef _Batch = int Function(int, int, int);
typedef _WindowNative = Int32 Function(Uint8, Int64, Int64, Int64, Int64);
typedef _Window = int Function(int, int, int, int, int);
typedef _Calls = ({_Batch batch, _Window window});
final _calls = _load();
bool get nativeProfileBroadcastAvailable => _calls != null;
const int maxGroupProfileRevision = 1 << 40;

_Calls? _load() {
  const batch = 'conest_contact_profile_batch_v1';
  const window = 'conest_contact_profile_window_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(batch) || !library.providesSymbol(window)) {
      return null;
    }
    final calls = (
      batch: library.lookupFunction<_BatchNative, _Batch>(batch, isLeaf: true),
      window: library.lookupFunction<_WindowNative, _Window>(
        window,
        isLeaf: true,
      ),
    );
    if (calls.batch(0, 10, 1) != 3 ||
        calls.batch(1, 10, 1) != 1 ||
        calls.batch(2, 10, 1) != 0 ||
        calls.batch(3, 10, 0) != -1 ||
        calls.batch(4, 10, 0) != 12 ||
        calls.batch(24, 2, 0) != 2 ||
        calls.window(1, 0, 0, 0, 0) != -1 ||
        calls.window(3, maxGroupProfileRevision, 0, 0, 0) != -1 ||
        calls.window(3, maxGroupProfileRevision - 1, 1, -1, 0) != 5 ||
        calls.window(5, 0, 1, 59999999, 0) != 15) {
      throw StateError('Profile broadcast ABI mismatch.');
    }
    return calls;
  }
  return null;
}

enum ProfileAudience { contacts, refusals, groups }

({int starts, bool withdraw}) profileBatch(
  ProfileAudience audience, {
  required int pending,
  required int active,
  required bool withdrawing,
  required bool previous,
  required bool sharing,
}) {
  final native = _calls;
  if (native != null) {
    final flags =
        audience.index |
        (withdrawing ? 4 : 0) |
        (previous ? 8 : 0) |
        (sharing ? 16 : 0);
    final result = native.batch(flags, pending, active);
    if (result < 0) throw StateError('Invalid profile worker count.');
    return (starts: result & 7, withdraw: result & 8 != 0);
  }
  final slots =
      switch (audience) {
        ProfileAudience.contacts => 4,
        ProfileAudience.refusals => 2,
        ProfileAudience.groups => 1,
      } -
      active;
  if (slots < 0) throw StateError('Invalid profile worker count.');
  return (
    starts: pending < slots ? pending : slots,
    withdraw:
        audience == ProfileAudience.contacts &&
        (withdrawing || previous) &&
        !sharing,
  );
}

typedef ProfileWindow = ({List<DateTime> recent, Duration wait});

/// Reserve an owner profile revision, or wake once when the oldest of
/// three current attempts expires. A forced send still uses this budget.
ProfileWindow? profileWindow({
  required DateTime now,
  required List<DateTime> attempts,
  required int revision,
  required bool current,
  required bool changed,
  required bool force,
}) {
  int age(int index) => index < attempts.length
      ? now.difference(attempts[index]).inMicroseconds
      : -1;
  if (attempts.length > 3) throw StateError('Invalid profile window.');
  final native = _calls;
  if (native != null) {
    final result = native.window(
      (current ? 1 : 0) | (changed ? 2 : 0) | (force ? 4 : 0),
      revision,
      age(0),
      age(1),
      age(2),
    );
    if (result < 0) return null;
    return (
      recent: [
        for (var i = 0; i < attempts.length; i++)
          if (result & (1 << i) != 0) attempts[i],
      ],
      wait: Duration(microseconds: result >> 3),
    );
  }
  if (!current ||
      (!changed && !force) ||
      revision < 0 ||
      revision >= maxGroupProfileRevision) {
    return null;
  }
  const minute = Duration(minutes: 1);
  final recent = <DateTime>[];
  Duration oldest = Duration.zero;
  for (final sample in attempts) {
    final delta = now.difference(sample);
    if (delta.isNegative || delta >= minute) continue;
    recent.add(sample);
    if (delta > oldest) oldest = delta;
  }
  return (
    recent: recent,
    wait: recent.length == 3 ? minute - oldest : Duration.zero,
  );
}

typedef ProfileHandoff<T> =
    Future<void>? Function(T target, bool withdrawing, bool Function() current);

/// One borrowed list and cursor per audience. A newer change replaces the
/// unsent pass and continues at the last cursor so frequent edits cannot
/// starve the tail. Workers retain only the individual target over awaits.
final class ProfileBroadcast<T> {
  ProfileBroadcast(this.audience);
  final ProfileAudience audience;
  Object? _turn;
  List<T>? _rows;
  int _cursor = 0;
  int _remaining = 0;
  int _active = 0;
  bool _withdrawing = false;
  ProfileHandoff<T>? _send;

  void retire() {
    _turn = null;
    _rows = null;
    _send = null;
    _remaining = 0;
    _withdrawing = false;
    _cursor = 0;
  }

  void offer(
    List<T> targets,
    ProfileHandoff<T> send, {
    bool withdrawing = false,
    bool sharing = false,
  }) {
    if (targets.isEmpty) {
      retire();
      return;
    }
    final plan = profileBatch(
      audience,
      pending: targets.length,
      active: _active,
      withdrawing: withdrawing,
      previous: _withdrawing,
      sharing: sharing,
    );
    _rows = targets;
    _remaining = targets.length;
    _send = send;
    _turn = Object();
    _withdrawing = plan.withdraw;
    _active += plan.starts;
    for (var i = 0; i < plan.starts; i++) {
      unawaited(_consume());
    }
  }

  Future<void>? _next() {
    final turn = _turn;
    final rows = _rows!;
    final send = _send!;
    if (rows.isEmpty) {
      retire();
      return null;
    }
    if (_cursor >= rows.length) _cursor = 0;
    final row = rows[_cursor++];
    if (--_remaining == 0) {
      _rows = null;
      _send = null;
    }
    return send(row, _withdrawing, () => identical(turn, _turn));
  }

  Future<void> _consume() async {
    try {
      var scanned = 0;
      while (_remaining > 0) {
        try {
          final sent = _next();
          if (sent != null) await sent;
        } on Object {
          // A failed handoff must not stop updates for other recipients.
        }
        if (++scanned == 64 && _remaining > 0) {
          scanned = 0;
          await Future<void>.delayed(Duration.zero);
        }
      }
    } finally {
      if (--_active == 0) retire();
    }
  }
}

import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum MembershipAction { hold, retire, current, signedDeparture }

typedef _RetryNative = Int32 Function(Int64, Int64, Int64, Int64, Uint8);
typedef _Retry = int Function(int, int, int, int, int);
typedef _ChangeNative = Int32 Function(Int64, Int64, Uint8);
typedef _Change = int Function(int, int, int);
typedef _Calls = ({_Retry retry, _Change change});
final _calls = _load();

_Calls? _load() {
  const retry = 'conest_membership_retry_v1';
  const change = 'conest_membership_change_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(retry) || !library.providesSymbol(change)) {
      return null;
    }
    final calls = (
      retry: library.lookupFunction<_RetryNative, _Retry>(retry, isLeaf: true),
      change: library.lookupFunction<_ChangeNative, _Change>(
        change,
        isLeaf: true,
      ),
    );
    if (calls.retry(1, 2, 1, 4999999, 1) != 0 ||
        calls.retry(1, 2, 1, 5000000, 2) != 1 ||
        calls.retry(1, 2, 1, 5000000, 1) != 2 ||
        calls.retry(1, 2, 1, 5000000, 6) != 3 ||
        calls.change(1, 1, 1) != 0 ||
        calls.change(1, 1, 3) != 1 ||
        calls.change(-1, 1, 0) != 1) {
      throw StateError('Membership delivery ABI mismatch.');
    }
    return calls;
  }
  return null;
}

bool get nativeMembershipRetryAvailable => _calls != null;

MembershipAction planMembershipRetry({
  required int queued,
  required int? live,
  required int attempts,
  required Duration elapsed,
  required bool active,
  required bool departing,
  required bool pinned,
  required bool blocked,
  required bool force,
}) {
  if (attempts < 0 ||
      queued < 0 ||
      (live != null && live < 0) ||
      (active && departing)) {
    return MembershipAction.hold;
  }
  final native = _calls;
  if (native != null) {
    final flags =
        (active ? 1 : 0) |
        (departing ? 2 : 0) |
        (pinned ? 4 : 0) |
        (blocked ? 8 : 0) |
        (force ? 16 : 0);
    return MembershipAction.values[native.retry(
      queued,
      live ?? -1,
      attempts,
      elapsed.inMicroseconds,
      flags,
    )];
  }
  if (live == null) return MembershipAction.retire;
  if (live < queued) return MembershipAction.hold;
  if (!active && (!departing || (!pinned && live != queued))) {
    return MembershipAction.retire;
  }
  final wait = attempts <= 1
      ? const Duration(seconds: 5)
      : const Duration(seconds: 15);
  if (blocked || attempts >= 50 || (!force && elapsed < wait)) {
    return MembershipAction.hold;
  }
  return departing && pinned
      ? MembershipAction.signedDeparture
      : MembershipAction.current;
}

bool changeMembershipTicket({
  required int? previous,
  required int incoming,
  bool ack = false,
  bool exact = false,
}) {
  if (incoming < 0 || (previous != null && previous < 0)) return false;
  final native = _calls;
  if (native != null) {
    return native.change(
          previous ?? -1,
          incoming,
          (ack ? 1 : 0) | (exact ? 2 : 0),
        ) ==
        1;
  }
  if (ack) return exact && previous == incoming;
  return previous == null || previous <= incoming;
}

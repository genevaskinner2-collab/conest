import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum MembershipAction { hold, retire, current, signedDeparture }

typedef _RetryNative = Int32 Function(Int64, Int64, Int64, Int64, Uint8);
typedef _Retry = int Function(int, int, int, int, int);
typedef _ChangeNative = Int32 Function(Int64, Int64, Uint8);
typedef _Change = int Function(int, int, int);
typedef _ViewNative = Int32 Function(Uint8);
typedef _View = int Function(int);
typedef _LeaveNative = Int32 Function(Uint8, Int64, Int64);
typedef _Leave = int Function(int, int, int);
typedef _Calls = ({_Retry retry, _Change change, _View? view, _Leave? leave});
final _calls = _load();

_Calls? _load() {
  const view = 'conest_group_access_v1';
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
    final access = library.providesSymbol(view)
        ? library.lookupFunction<_ViewNative, _View>(view, isLeaf: true)
        : null;
    if (access != null &&
        (access(9) != 0 ||
            access(112) != 1 ||
            access(137) != 2 ||
            access(96) != 3)) {
      throw StateError('Group visibility ABI mismatch.');
    }
    const departure = 'conest_group_leave_ticket_v1';
    final leave = library.providesSymbol(departure)
        ? library.lookupFunction<_LeaveNative, _Leave>(departure, isLeaf: true)
        : null;
    if (leave != null &&
        (leave(1, 3, 4) != 1 ||
            leave(1, 3, 5) != 0 ||
            leave(133, 3, 5) != 2 ||
            leave(141, 3, 4) != 0 ||
            leave(121, 3, 3) != 3 ||
            leave(121, 4, 3) != 0)) {
      throw StateError('Group departure ABI mismatch.');
    }
    final calls = (
      leave: leave,
      view: access,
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

enum GroupAccess { hidden, history, member, gateway }

bool get nativeGroupAccessAvailable => _calls?.view != null;

GroupAccess groupAccess({
  required bool hidden,
  required bool dissolved,
  required bool removed,
  required bool active,
  required bool account,
  required bool gatewayMember,
  required bool gatewayLinked,
  bool newerMembership = false,
}) {
  final view = _calls?.view;
  if (view != null) {
    final flags =
        (hidden ? 1 : 0) |
        (dissolved ? 2 : 0) |
        (removed ? 4 : 0) |
        (active ? 8 : 0) |
        (account ? 16 : 0) |
        (gatewayMember ? 32 : 0) |
        (gatewayLinked ? 64 : 0) |
        (newerMembership ? 128 : 0);
    return GroupAccess.values[view(flags)];
  }
  final eligible = !removed && !dissolved;
  if (hidden && !(eligible && active && newerMembership)) {
    return GroupAccess.hidden;
  }
  if (!eligible) return GroupAccess.history;
  if (active) return GroupAccess.member;
  if (!account && gatewayMember && gatewayLinked) return GroupAccess.gateway;
  return GroupAccess.history;
}

enum GroupDeparture { reject, legacy, signed, retry }

bool get nativeGroupDepartureAvailable => _calls?.leave != null;

GroupDeparture groupDeparture({
  required bool current,
  required bool fromOwner,
  required bool account,
  required bool bound,
  required bool matches,
  required bool retry,
  required bool departed,
  required bool owner,
  required int version,
  required int? claimed,
}) {
  if (claimed != null && claimed < 1) return GroupDeparture.reject;
  final native = _calls?.leave;
  if (native != null) {
    final flags =
        (current ? 1 : 0) |
        (fromOwner ? 2 : 0) |
        (account ? 4 : 0) |
        (bound ? 8 : 0) |
        (matches ? 16 : 0) |
        (retry ? 32 : 0) |
        (departed ? 64 : 0) |
        (owner ? 128 : 0);
    return GroupDeparture.values[native(flags, version, claimed ?? -1)];
  }
  if (!current ||
      fromOwner ||
      version < 1 ||
      version == 0x7fffffffffffffff ||
      bound != matches) {
    return GroupDeparture.reject;
  }
  if (retry) {
    return departed && bound && version == claimed
        ? GroupDeparture.retry
        : GroupDeparture.reject;
  }
  if (departed) return GroupDeparture.reject;
  if (account) {
    return owner ? GroupDeparture.signed : GroupDeparture.reject;
  }
  return bound || claimed == null || claimed == version + 1
      ? GroupDeparture.legacy
      : GroupDeparture.reject;
}

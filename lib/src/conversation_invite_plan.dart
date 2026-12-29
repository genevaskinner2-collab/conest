import 'dart:ffi';
import 'native_library.dart' show conestNativeLibraryCandidates;

enum InviteSource { manual, request, group, decline, cancel }

enum InviteAction {
  stale,
  selfInvite,
  duplicate,
  outsideGroup,
  reconnect,
  crossed,
  queue,
  queueForReview,
  accept,
  acceptForReview,
  decline,
  cancel,
  ignore;

  bool get review => this == queueForReview || this == acceptForReview;
  bool get accepted => this == accept || this == acceptForReview;
}

typedef _Native = Int32 Function(Uint8, Uint16);
typedef _Plan = int Function(int, int);
final _plan = _load();

_Plan? _load() {
  const name = 'conest_contact_invitation_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final plan = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (plan(0, 0) != 0 ||
        plan(0, 3) != 1 ||
        plan(1, 549) != 2 ||
        plan(2, 1) != 3 ||
        plan(1, 541) != 4 ||
        plan(1, 557) != 5 ||
        plan(2, 257) != 6 ||
        plan(2, 385) != 7 ||
        plan(1, 513) != 8 ||
        plan(1, 641) != 9 ||
        plan(3, 513) != 10 ||
        plan(4, 37) != 11 ||
        plan(4, 5) != 12 ||
        plan(5, 1) != -1) {
      throw StateError('Contact invitation ABI mismatch.');
    }
    return plan;
  }
  return null;
}

bool get nativeInviteAvailable => _plan != null;

InviteAction inviteAction(
  InviteSource source, {
  required bool current,
  required bool own,
  bool known = false,
  bool pinned = false,
  bool reconnect = false,
  bool waiting = false,
  bool blocked = false,
  bool predecessor = false,
  bool member = false,
  bool requested = false,
}) {
  final plan = _plan;
  if (plan != null) {
    final flags =
        (current ? 1 : 0) |
        (own ? 2 : 0) |
        (known ? 4 : 0) |
        (pinned ? 8 : 0) |
        (reconnect ? 16 : 0) |
        (waiting ? 32 : 0) |
        (blocked ? 64 : 0) |
        (predecessor ? 128 : 0) |
        (member ? 256 : 0) |
        (requested ? 512 : 0);
    return InviteAction.values[plan(source.index, flags)];
  }
  if (!current) return InviteAction.stale;
  if (source == InviteSource.cancel) {
    return known && waiting && !own ? InviteAction.cancel : InviteAction.ignore;
  }
  if (source == InviteSource.decline) {
    return requested && !own ? InviteAction.decline : InviteAction.ignore;
  }
  final approval = source == InviteSource.request;
  if (approval && !requested) return InviteAction.stale;
  if (source == InviteSource.group && (!member || own)) {
    return InviteAction.outsideGroup;
  }
  if (own) return InviteAction.selfInvite;
  if (known) {
    if (source != InviteSource.group && pinned && !blocked) {
      if (reconnect) return InviteAction.reconnect;
      if (approval && waiting) return InviteAction.crossed;
    }
    return InviteAction.duplicate;
  }
  if (approval) {
    return predecessor ? InviteAction.acceptForReview : InviteAction.accept;
  }
  return predecessor ? InviteAction.queueForReview : InviteAction.queue;
}

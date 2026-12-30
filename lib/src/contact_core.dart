import 'dart:ffi';

import 'account/account_model.dart' show maxDeviceListVersion;
import 'native_library.dart' show conestNativeLibraryCandidates;

export 'conversation_contact_settings_plan.dart'
    show RoutingChange, refusalTime;
export 'conversation_route_plan.dart'
    show RouteObservation, ProfileMerge, ProfileAction, PendingRouteProbes;
export 'conversation_exchange_plan.dart'
    show ContactExchange, exchangePlan, exchangeFields, pendingRequestMask;
export 'conversation_invite_plan.dart' show InviteSource, InviteAction, inviteAction;
export 'conversation_contacts.dart' show ContactLifecycle, PairingPhase, RemovalNotice;

enum ProposalState {
  protected,
  vacant,
  sameSource,
  incomingPreferred,
  currentPreferred,
}

enum ProposalAction { keep, propose, revise, withdraw, remember }

enum ContactTurn { pull, serve, accept, retry }

enum LinkContactAction { keepLocal, importNew, conflict, merge, replace }

enum InboxReview { unavailable, pending, approving, active }

enum InboxBinding { legacy, draft, approved, mismatch }

enum HeldAction { discard, hold, seal, replay }

enum InboxSpace { append, replaceSender, replacePending, defer }

enum ContactRosterAction { ignore, update, revokeOnly }

_ThreeInts? _loadSource() {
  const name = 'conest_contact_source_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_ThreeIntsNative, _ThreeInts>(
    name,
    isLeaf: true,
  );
  if (select(0, 0, 0) != 1 ||
      select(3, 112, 0) != 2 ||
      select(3, 112, -1) != 3 ||
      select(3, 112, 1) != 4 ||
      select(3, 48, -1) != 0 ||
      select(3, 127, 0) != 0 ||
      select(3, 128, 0) != -1) {
    throw StateError('Contact draft source ABI mismatch');
  }
  return select;
}

typedef ContactProjection = ({int live, int skip, int take, bool? terminal});

_ThreeInts? _loadProjection() {
  const name = 'conest_contact_projection_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final plan = library.lookupFunction<_ThreeIntsNative, _ThreeInts>(
    name,
    isLeaf: true,
  );
  if (plan(0, 21, 1) != 20 ||
      plan(0, 20, 1) != (20 | (2 << 23)) ||
      plan(0, 20, 0) != (20 | (1 << 23)) ||
      plan(8180, 4096, 1) != ((4084 << 5) | (12 << 18) | (1 << 23)) ||
      plan(0, -1, 0) != -1) {
    throw StateError('Contact projection ABI mismatch');
  }
  return plan;
}

_ThreeInts? _loadWithdrawals() {
  const name = 'conest_contact_withdrawals_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final plan = library.lookupFunction<_ThreeIntsNative, _ThreeInts>(
    name,
    isLeaf: true,
  );
  if (plan(0, 19, 2) != (19 | (1 << 18)) ||
      plan(0, 19, 1) != (19 | (1 << 18) | (1 << 23)) ||
      plan(4100, 4, 4097) != ((4096 << 5) | (1 << 18) | (1 << 23)) ||
      plan(0, 1, -1) != -1) {
    throw StateError('Contact withdrawal ABI mismatch');
  }
  return plan;
}

_ThreeInts? _loadReceipt() {
  const name = 'conest_contact_receipt_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final accept = library.lookupFunction<_ThreeIntsNative, _ThreeInts>(
    name,
    isLeaf: true,
  );
  if (accept(0, 20, 0) != 1 ||
      accept(20, 0, 23) != 1 ||
      accept(20, 0, 47) != 1 ||
      accept(20, 0, 31) != 0 ||
      accept(8180, 13, 11) != 0 ||
      accept(0, 0, -1) != 0) {
    throw StateError('Contact receipt ABI mismatch');
  }
  return accept;
}

_ThreeInts? _loadRoster() {
  const name = 'conest_contact_roster_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_ThreeIntsNative, _ThreeInts>(
    name,
    isLeaf: true,
  );
  if (select(5, 5, 1) != 0 ||
      select(5, 21, 1) != 1 ||
      select(5, 22, 3) != 2 ||
      select(5, 6, 7) != 2 ||
      select(5, 6, 8) != -1) {
    throw StateError('Contact roster ABI mismatch');
  }
  return select;
}

_Page? _loadInboxSpace() {
  const name = 'conest_contact_inbox_space_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_Native, _Page>(name, isLeaf: true);
  if (select(255, 63, 1, 0) != 0 ||
      select(256, 64, 1, 1) != 1 ||
      select(256, 0, 1, 0) != 2 ||
      select(256, 0, 0, 0) != 3 ||
      select(256, 64, 193, 0) != -1) {
    throw StateError('Contact inbox capacity ABI mismatch');
  }
  return select;
}

_Page? _loadHeld() {
  const name = 'conest_contact_held_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_Native, _Page>(name, isLeaf: true);
  if (select(1, 0, 0, 1) != 1 ||
      select(2, 1, 0, 1) != 2 ||
      select(3, 0, 0, 1) != 0 ||
      select(3, 2, 0, 1) != 3 ||
      select(3, 2, 0, 604800000) != 0 ||
      select(4, 2, 0, 1) != -1) {
    throw StateError('Contact inbox ABI mismatch');
  }
  return select;
}

typedef _Link = int Function(int);

_Link? _loadLink() {
  const name = 'conest_contact_link_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<Int32 Function(Uint32), _Link>(
    name,
    isLeaf: true,
  );
  if (select(53) != 4 ||
      select(55) != 0 ||
      select(61) != 0 ||
      select(5) != 2 ||
      select(64) != -1) {
    throw StateError('Contact link ABI mismatch');
  }
  return select;
}

typedef _CursorNative =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Cursor = int Function(int, int, int, int, int, int);

typedef SiblingProtocols = ({
  int accepted,
  bool retireRepair,
  bool retireHistory,
});
typedef _ThreeIntsNative = Int64 Function(Int64, Int64, Int64);
typedef _ThreeInts = int Function(int, int, int);

// All contact commands must come from the same library. Older images
// may implement a subset.
DynamicLibrary? _loadContacts() {
  for (final path in conestNativeLibraryCandidates()) {
    try {
      return DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
  }
  return null;
}

final _contacts = _loadContacts();

_ThreeInts? _loadWindowProtocols() {
  const name = 'conest_sibling_protocols_v2';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_ThreeIntsNative, _ThreeInts>(
    name,
    isLeaf: true,
  );
  if (select(0, 12, 1) != 12 ||
      select(0, 8, 1) != 0 ||
      select(12, 4, 0) != 36 ||
      select(15, 0, 1) != 48 ||
      select(0, 16, 1) != -1) {
    throw StateError('History window protocol ABI mismatch');
  }
  return select;
}

_ThreeInts? _loadProtocols() {
  const name = 'conest_sibling_protocols_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_ThreeIntsNative, _ThreeInts>(
    name,
    isLeaf: true,
  );
  if (select(7, 0, 1) != 24 ||
      select(7, 0, -1) != 7 ||
      select(7, 4, 0) != 12 ||
      select(0, 2, 1) != 0) {
    throw StateError('Sibling protocol ABI mismatch');
  }
  return select;
}

_Cursor? _loadFinish() {
  const name = 'conest_contact_turn_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_CursorNative, _Cursor>(
    name,
    isLeaf: true,
  );
  if (select(10, 10, -1, 20, 20, 1) != 40 ||
      select(10, 10, -1, 20, 20, 3) != 81 ||
      select(10, 10, -1, 20, 20, 11) != 80 ||
      select(10, 10, -1, 20, 40, 3) != -1) {
    throw StateError('Contact turn ABI mismatch');
  }
  return select;
}

_ThreeInts? _loadFirstWake() {
  const name = 'conest_contact_first_wake_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_ThreeIntsNative, _ThreeInts>(
    name,
    isLeaf: true,
  );
  if (select(100, 10, -1) != 17999910 ||
      select(100, 10, -2) != -1 ||
      select(100, 10, 0) != -1 ||
      select(36000000, 18000000, 0) != 0) {
    throw StateError('First contact wake ABI mismatch');
  }
  return select;
}

_Cursor? _loadWake() {
  const name = 'conest_contact_wake_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_CursorNative, _Cursor>(
    name,
    isLeaf: true,
  );
  if (select(100, 8, 10, 20, 0, 0) != 17999910 ||
      select(100, 8, 10, 20, 1, 0) != -1 ||
      select(100, 8, 10, 0, 0, 0) != -1 ||
      select(36000000, 18000000, 0, 4100, 1, 1) != 0) {
    throw StateError('Contact wake ABI mismatch');
  }
  return select;
}

_Cursor? _loadCursor() {
  const symbol = 'conest_contact_cursor_v1';
  final library = _contacts;
  if (library == null) return null;
  if (!library.providesSymbol(symbol)) return null;
  final select = library.lookupFunction<_CursorNative, _Cursor>(
    symbol,
    isLeaf: true,
  );
  if (select(0, 100, -1, -1, 4100, 0) != 0 ||
      select(1, 100, -1, -1, 4100, 1) != 4100 ||
      select(2, 100, -1, -1, 20, 1) != -1 ||
      select(3, 100, 99, -1, 20, 1) != 20) {
    throw StateError('Contact cursor ABI mismatch');
  }
  return select;
}

typedef _Native = Int64 Function(Int64, Int64, Int64, Int64);
typedef _Page = int Function(int, int, int, int);

_Page? _load() {
  final library = _contacts;
  if (library == null) return null;
  const symbol = 'conest_contact_page_v1';
  if (!library.providesSymbol(symbol)) return null;
  final page = library.lookupFunction<_Native, _Page>(symbol, isLeaf: true);
  if (page(2, 1 | (2 << 3), 2, 1) != (1 | (3 << 3))) {
    throw StateError('Contact page ABI mismatch');
  }
  return page;
}

_Cursor? _loadAdmission() {
  const name = 'conest_contact_page_v2';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_CursorNative, _Cursor>(
    name,
    isLeaf: true,
  );
  if (select(2, 9, 2, 2, 1, 0) != 32 ||
      select(2, 9, 2, 2, 1, 2) != 33 ||
      select(2, 9, 2, 2, 0, 1) != 1 ||
      select(2, 9, 2, 2, 1, 4) != -1) {
    throw StateError('Contact admission ABI mismatch');
  }
  return select;
}

/// No strings, handles or secret material cross the boundary.
class ContactCore {
  static const maxVersionStep = 16;
  static final _ThreeInts? _roster = _loadRoster();
  static bool get nativeRoster => _roster != null;

  static ContactRosterAction roster({
    required int current,
    required int offered,
    required bool pinned,
    required bool newRevocation,
    bool restricted = false,
  }) {
    final select = _roster;
    if (select != null) {
      final flags =
          (pinned ? 1 : 0) | (newRevocation ? 2 : 0) | (restricted ? 4 : 0);
      final result = select(current, offered, flags);
      if (result == -1) return ContactRosterAction.ignore;
      if (result < 0 || result >= ContactRosterAction.values.length) {
        throw StateError('Invalid contact roster decision');
      }
      return ContactRosterAction.values[result];
    }
    if (current < 0 ||
        current > maxDeviceListVersion ||
        offered < 1 ||
        offered > maxDeviceListVersion) {
      return ContactRosterAction.ignore;
    }
    if (!restricted &&
        offered > current &&
        (current == 0 || offered - current <= maxVersionStep)) {
      return ContactRosterAction.update;
    }
    return pinned && newRevocation
        ? ContactRosterAction.revokeOnly
        : ContactRosterAction.ignore;
  }

  static final _Page? _space = _loadInboxSpace();
  static bool get nativeInboxSpace => _space != null;

  static InboxSpace inboxSpace(
    int total,
    int sender,
    int pending,
    int senderPending,
  ) {
    final select = _space;
    if (select != null) {
      final result = select(total, sender, pending, senderPending);
      if (result == -1) return InboxSpace.defer;
      if (result < 0 || result >= InboxSpace.values.length) {
        throw StateError('Invalid contact inbox capacity');
      }
      return InboxSpace.values[result];
    }
    if (total < 0 || total > 256 || sender < 0 || sender > 64 ||
        sender > total || pending < 0 || pending > total ||
        senderPending < 0 || senderPending > sender ||
        senderPending > pending || pending - senderPending > total - sender) {
      return InboxSpace.defer;
    }
    if (sender == 64) {
      return senderPending > 0 ? InboxSpace.replaceSender : InboxSpace.defer;
    }
    if (total == 256) {
      return pending > 0 ? InboxSpace.replacePending : InboxSpace.defer;
    }
    return InboxSpace.append;
  }

  static final _Page? _held = _loadHeld();
  static bool get nativeHeld => _held != null;

  static HeldAction held(
    InboxReview review,
    InboxBinding binding,
    int receivedMs,
    int nowMs,
  ) {
    final select = _held;
    if (select != null) {
      final result = select(review.index, binding.index, receivedMs, nowMs);
      if (result < 0 || result >= HeldAction.values.length) {
        throw StateError('Invalid contact inbox decision');
      }
      return HeldAction.values[result];
    }
    // Older libraries have no contact inbox command.
    if (receivedMs < 0 ||
        receivedMs > nowMs ||
        nowMs - receivedMs >= const Duration(days: 7).inMilliseconds) {
      return HeldAction.discard;
    }
    return switch ((review, binding)) {
      (InboxReview.pending, InboxBinding.legacy || InboxBinding.draft) =>
        HeldAction.hold,
      (InboxReview.approving, InboxBinding.legacy || InboxBinding.draft) =>
        HeldAction.seal,
      (InboxReview.active, InboxBinding.approved) => HeldAction.replay,
      _ => HeldAction.discard,
    };
  }

  static final _source = _loadSource();
  static bool get nativeSource => _source != null;

  static ProposalState source({
    required bool present,
    required bool pending,
    required bool archived,
    required bool conflictingKeys,
    required bool hidden,
    required bool trustedKey,
    required bool replacement,
    required bool verified,
    required bool accountDevice,
    required bool removed,
    required bool withdrawn,
    required bool invited,
    required bool sameIdentity,
    required bool unedited,
    required bool authorized,
    required int sourceOrder,
  }) {
    final local = (present ? 1 : 0) |
        (pending ? 2 : 0) |
        (archived ? 4 : 0) |
        (conflictingKeys ? 8 : 0) |
        (hidden ? 16 : 0) |
        (trustedKey ? 32 : 0) |
        (replacement ? 64 : 0) |
        (verified ? 128 : 0);
    final evidence = (accountDevice ? 1 : 0) |
        (removed ? 2 : 0) |
        (withdrawn ? 4 : 0) |
        (invited ? 8 : 0) |
        (sameIdentity ? 16 : 0) |
        (unedited ? 32 : 0) |
        (authorized ? 64 : 0);
    final select = _source;
    if (select != null) {
      final result = select(local, evidence, sourceOrder.sign);
      if (result < 0 || result >= ProposalState.values.length) {
        throw StateError('Invalid draft source decision');
      }
      return ProposalState.values[result];
    }
    if (accountDevice || removed || withdrawn || invited) {
      return ProposalState.protected;
    }
    if (local == 0) return ProposalState.vacant;
    if (local != 3 || !sameIdentity || !unedited || !authorized) {
      return ProposalState.protected;
    }
    if (sourceOrder == 0) return ProposalState.sameSource;
    return sourceOrder < 0
        ? ProposalState.incomingPreferred
        : ProposalState.currentPreferred;
  }

  static final _Link? _link = _loadLink();
  static bool get nativeLink => _link != null;

  static LinkContactAction link({
    required bool granted,
    required bool removed,
    required bool known,
    required bool protected,
    required bool sameIdentity,
    required bool replace,
  }) {
    final select = _link;
    if (select != null) {
      final result = select(
        (granted ? 1 : 0) |
            (removed ? 2 : 0) |
            (known ? 4 : 0) |
            (protected ? 8 : 0) |
            (sameIdentity ? 16 : 0) |
            (replace ? 32 : 0),
      );
      if (result < 0 || result >= LinkContactAction.values.length) {
        throw StateError('Invalid contact link decision');
      }
      return LinkContactAction.values[result];
    }
    if (!granted || removed || protected) return LinkContactAction.keepLocal;
    if (!known) return LinkContactAction.importNew;
    if (!sameIdentity) return LinkContactAction.conflict;
    return replace ? LinkContactAction.replace : LinkContactAction.merge;
  }

  static final _ThreeInts? _protocols = _loadProtocols();
  static bool get nativeProtocols => _protocols != null;

  // Private to the ABI. Never use application enum ordinals here.
  static const repair = 1;
  static const mutations = 2;
  static const history = 4;
  static const window = 8;
  static final _windowProtocols = _loadWindowProtocols();
  static bool get nativeWindowProtocols => _windowProtocols != null;

  static SiblingProtocols protocolsWithWindow(int prior, int offered, int order) {
    if ((prior | offered) & ~15 != 0 || order < -1 || order > 1) {
      throw ArgumentError('Invalid sibling protocols');
    }
    final select = _windowProtocols;
    if (select != null) {
      final result = select(prior, offered, order);
      if (result < 0 || result > 63) {
        throw StateError('Invalid window protocol result');
      }
      return (
        accepted: result & 15,
        retireRepair: result & 16 != 0,
        retireHistory: result & 32 != 0,
      );
    }
    // A v1 library still owns negotiation of its three original bits.
    final legacy = protocols(prior & 7, offered & 7, order);
    final active = order < 0 ? prior : order > 0 ? offered : prior & offered;
    final mask = legacy.accepted & history != 0 ? active & window : 0;
    return (
      accepted: legacy.accepted | mask,
      retireRepair: legacy.retireRepair,
      retireHistory: legacy.retireHistory || prior & ~mask & window != 0,
    );
  }

  static SiblingProtocols protocols(int prior, int offered, int order) {
    if ((prior | offered) & ~7 != 0 || order < -1 || order > 1) {
      throw ArgumentError('Invalid sibling protocols');
    }
    final select = _protocols;
    if (select != null) {
      final decision = select(prior, offered, order);
      if (decision < 0 || decision > 31) {
        throw StateError('Invalid sibling protocol result');
      }
      return (
        accepted: decision & 7,
        retireRepair: decision & 8 != 0,
        retireHistory: decision & 16 != 0,
      );
    }
    var next = order < 0
        ? prior
        : order == 0
        ? prior & offered
        : offered;
    if (next & repair == 0) next &= ~mutations;
    final removed = prior & ~next;
    return (
      accepted: next,
      retireRepair: removed & (repair | mutations) != 0,
      retireHistory: removed & history != 0,
    );
  }

  static final _Page? _native = _load();
  static bool get isNative => _native != null;
  static final _wake = _loadWake();
  static bool get nativeWake => _wake != null;

  static final _firstWake = _loadFirstWake();
  static bool get nativeFirstWake => _firstWake != null;

  /// A first-page timer requires an actual outstanding ticket. Its debit
  /// can be durable before there has been a single receipt for this peer.
  static Duration? wake({
    required int now,
    required Object? request,
    required Object? receipt,
    required Object? offset,
    required bool pending,
    required bool mutations,
  }) {
    if (request is! int || offset is! int) return null;
    const window = 5 * Duration.millisecondsPerHour;
    if (offset == 0) {
      if (!pending || (receipt != null && (receipt is! int || receipt < 0))) {
        return null;
      }
      final first = _firstWake;
      final previous = receipt as int?;
      if (first != null) {
        final delay = first(now, request, previous ?? -1);
        if (delay == -1) return null;
        if (delay < 0 || delay > window) {
          throw StateError('Invalid first contact wake delay');
        }
        return Duration(milliseconds: delay);
      }
      if (request < 0 || request > now ||
          (previous != null && request - previous < window)) {
        return null;
      }
      final age = now - request;
      return age >= window ? Duration.zero : Duration(milliseconds: window - age);
    }
    if (receipt is! int) return null;
    final native = _wake;
    if (native != null) {
      final delay = native(
        now,
        request,
        receipt,
        offset,
        pending ? 1 : 0,
        mutations ? 1 : 0,
      );
      if (delay == -1) return null;
      if (delay < 0 || delay > window) {
        throw StateError('Invalid contact wake delay');
      }
      return Duration(milliseconds: delay);
    }
    if (request < 0 ||
        receipt < 0 ||
        request > now ||
        receipt > now ||
        offset <= 0 ||
        offset >= (mutations ? 8192 : 4096) ||
        offset % 20 != 0) {
      return null;
    }
    if (pending
        ? request - receipt < window
        : receipt < request || receipt - request >= window) {
      return null;
    }
    final age = now - (pending ? request : receipt);
    return age >= window ? Duration.zero : Duration(milliseconds: window - age);
  }

  static final _Cursor? _cursor = _loadCursor();
  static bool get nativeCursor => _cursor != null;

  /// A malformed debit is never treated as missing. Only a fresh pull
  /// from an older peer can rewind a cursor past the contact section.
  static int? cursor(
    ContactTurn turn,
    int now,
    Object? debit,
    Object? received,
    Object? offset,
    bool mutations,
  ) {
    if (offset is! int ||
        (debit != null && (debit is! int || debit < 0)) ||
        (received != null && (received is! int || received < 0))) {
      return null;
    }
    final at = debit as int?;
    final last = received as int?;
    final select = _cursor;
    if (select != null) {
      final result = select(
        turn.index,
        now,
        at ?? -1,
        last ?? -1,
        offset,
        mutations ? 1 : 0,
      );
      if (result == -1) return null;
      if (result < 0 ||
          result >= (mutations ? 8192 : 4096) ||
          result % 20 != 0 ||
          (result != offset &&
              !(turn == ContactTurn.pull &&
                  result == 0 &&
                  !mutations &&
                  offset >= 4096 &&
                  offset < 8192))) {
        throw StateError('Invalid contact cursor result');
      }
      return result;
    }
    // Libraries predating the optional cursor entry point.
    if (now < 0 ||
        (at != null && at > now) ||
        (last != null && last > now) ||
        offset < 0 ||
        offset >= 8192 ||
        offset % 20 != 0) {
      return null;
    }
    bool due(int? value) =>
        value == null || now - value >= const Duration(hours: 5).inMilliseconds;
    final allowed = switch (turn) {
      ContactTurn.pull => due(at) && due(last),
      ContactTurn.serve => due(at),
      ContactTurn.accept => !due(at) && due(last),
      ContactTurn.retry => !due(at),
    };
    if (!allowed) return null;
    if (!mutations && offset >= 4096) {
      return turn == ContactTurn.pull ? 0 : null;
    }
    return offset;
  }

  static final _projection = _loadProjection();
  static bool get nativeProjection => _projection != null;

  static final _withdrawals = _loadWithdrawals();
  static bool get nativeWithdrawals => _withdrawals != null;

  static ContactProjection project(
    int offset,
    int contacts,
    bool mutations, {
    int? withdrawals,
  }) {
    if ((withdrawals != null && (!mutations || withdrawals < 0)) ||
        offset < 0 ||
        offset >= (mutations ? 8192 : 4096) ||
        offset % 20 != 0 ||
        contacts < 0) {
      throw ArgumentError('Invalid contact page');
    }
    final plan = withdrawals == null ? _projection : _withdrawals;
    if (plan != null) {
      final result = plan(offset, contacts, withdrawals ?? (mutations ? 1 : 0));
      final live = result & 31;
      final skip = (result >> 5) & 8191;
      final take = (result >> 18) & 31;
      final boundary = result >> 23;
      if (result < 0 ||
          boundary > 2 ||
          live + take > 20 ||
          (live > 0 && (offset + live > contacts || offset + live > 4096)) ||
          skip + take > (withdrawals ?? 4096) ||
          (withdrawals != null && (boundary == 2 || offset + live + take > 8192)) ||
          (!mutations && (take != 0 || boundary == 2))) {
        throw StateError('Invalid contact projection');
      }
      return (
        live: live,
        skip: skip,
        take: take,
        terminal: boundary == 2 ? null : boundary == 1,
      );
    }
    final count = contacts.clamp(0, 4096);
    final live = (count - offset).clamp(0, 20);
    if (withdrawals != null) {
      final available = withdrawals.clamp(0, 8192 - count);
      final skip = (offset - count).clamp(0, available);
      return (
        live: live,
        skip: skip,
        take: (available - skip).clamp(0, 20 - live),
        terminal: offset + 20 >= count + available,
      );
    }
    final atEnd = offset + 20 >= count;
    if (!mutations || !atEnd) {
      return (live: live, skip: 0, take: 0, terminal: atEnd);
    }
    final skip = (offset - count).clamp(0, 4096);
    final take = (20 - live).clamp(0, 4096 - skip);
    return (
      live: live,
      skip: skip,
      take: take,
      terminal: skip + take == 4096 ? true : null,
    );
  }

  static final _receipt = _loadReceipt();
  static bool get nativeReceipt => _receipt != null;

  static bool receipt({
    required int offset,
    required int count,
    required bool mutations,
    required bool stamped,
    required bool same,
    required bool end,
    bool? rememberedEnd,
  }) {
    final native = _receipt;
    if (native != null) {
      final flags = (mutations ? 1 : 0) |
          (stamped ? 2 : 0) |
          (same ? 4 : 0) |
          (end ? 8 : 0) |
          (rememberedEnd == null ? 0 : rememberedEnd ? 32 : 16);
      return native(offset, count, flags) == 1;
    }
    final limit = mutations ? 8192 : 4096;
    if (offset < 0 ||
        offset >= limit ||
        offset % 20 != 0 ||
        count < 0 ||
        count > 20 ||
        offset + count > limit ||
        (!end && offset + 20 >= limit) ||
        stamped != mutations) {
      return false;
    }
    return same
        ? stamped && count == 0 && rememberedEnd == end
        : rememberedEnd == null;
  }

  static final _finish = _loadFinish();
  static bool get nativeFinish => _finish != null;

  /// A handoff keeps the reservation's position. A page may advance only
  /// while its ticket is current, with no receipt for provisional results.
  static ({int offset, bool remember})? finish({
    required int now,
    required Object? debit,
    required int offset,
    required Object? reserved,
    required bool mutations,
    Object? received,
    bool? end,
    bool deferred = false,
  }) {
    if (debit is! int ||
        debit < 0 ||
        reserved is! int ||
        (received != null && (received is! int || received < 0)) ||
        (end == null && (received != null || deferred))) {
      return null;
    }
    final native = _finish;
    final limit = mutations ? 8192 : 4096;
    if (native == null) {
      final turn = end == null ? ContactTurn.retry : ContactTurn.accept;
      if (reserved != offset ||
          cursor(turn, now, debit, received, offset, mutations) == null) {
        return null;
      }
      if (end == null) return (offset: offset, remember: false);
      return (
        offset: end || offset + 20 >= limit ? 0 : offset + 20,
        remember: mutations && !deferred,
      );
    }
    final bits = native(
      now,
      debit,
      received as int? ?? -1,
      offset,
      reserved,
      (mutations ? 1 : 0) |
          (end != null ? 2 : 0) |
          (end == true ? 4 : 0) |
          (deferred ? 8 : 0),
    );
    if (bits == -1) return null;
    final next = bits >> 1;
    if (next < 0 ||
        next >= limit ||
        next % 20 != 0 ||
        (end == null && next != offset) ||
        (bits.isOdd && (!mutations || deferred || end == null))) {
      throw StateError('Invalid contact turn result');
    }
    return (offset: next, remember: bits.isOdd);
  }

  static final _Cursor? _admit = _loadAdmission();
  static bool get nativeAdmission => _admit != null;

  static List<ProposalAction> decide(
    List<ProposalState> states,
    int removed,
    int room, {
    int evidenceRoom = 4096,
    int recorded = 0,
  }) {
    final n = states.length;
    if (n > 20 ||
        (removed | recorded) >> n != 0 ||
        room < 0 ||
        room > 4096 ||
        evidenceRoom < 0 ||
        evidenceRoom > 4096) {
      throw ArgumentError('Invalid contact page');
    }
    final admit = _admit;
    final page = _native;
    if (admit == null && (page == null || evidenceRoom < n)) {
      // Older libraries lack the second capacity limit. Reserve space
      // for fresh withdrawals before walking additions in wire order.
      var reserve = 0;
      if (evidenceRoom < n) {
        final fresh = removed & ~recorded;
        for (var i = 0; i < n; i++) {
          if (fresh & (1 << i) != 0 && states[i] == ProposalState.vacant) {
            reserve++;
          }
        }
      }
      return List.generate(n, (i) {
        final state = states[i];
        if (state == ProposalState.protected) return ProposalAction.keep;
        final bit = 1 << i;
        final withdrawal = removed & bit != 0;
        if (state == ProposalState.vacant) {
          if (!withdrawal && room == 0) return ProposalAction.keep;
          if (recorded & bit == 0) {
            if (evidenceRoom <= (withdrawal ? 0 : reserve)) {
              return ProposalAction.keep;
            }
            evidenceRoom--;
            if (withdrawal && reserve > 0) reserve--;
          }
          if (withdrawal) return ProposalAction.remember;
          room--;
          return ProposalAction.propose;
        }
        if (withdrawal) return ProposalAction.withdraw;
        return state == ProposalState.currentPreferred
            ? ProposalAction.keep
            : ProposalAction.revise;
      }, growable: false);
    }
    var packed = 0;
    for (var i = 0; i < n; i++) {
      packed |= states[i].index << (3 * i);
    }
    final result = admit == null
        ? page!(n, packed, removed, room)
        : admit(n, packed, removed, room, evidenceRoom, recorded);
    if (result < 0 || result >> (3 * n) != 0) {
      throw StateError('Contact page rejected');
    }
    return List.generate(
      n,
      (i) => ProposalAction.values[(result >> (3 * i)) & 7],
      growable: false,
    );
  }
}

import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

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
  if (select(53) != 4 || select(55) != 0 || select(61) != 0 ||
      select(5) != 2 || select(64) != -1) {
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
typedef _ProtocolsNative = Int64 Function(Int64, Int64, Int64);
typedef _Protocols = int Function(int, int, int);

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

_Protocols? _loadProtocols() {
  const name = 'conest_sibling_protocols_v1';
  final library = _contacts;
  if (library == null || !library.providesSymbol(name)) return null;
  final select = library.lookupFunction<_ProtocolsNative, _Protocols>(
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

/// No strings, handles or secret material cross the boundary.
class ContactCore {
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

  static final _Protocols? _protocols = _loadProtocols();
  static bool get nativeProtocols => _protocols != null;

  // Private to the ABI. Never use application enum ordinals here.
  static const repair = 1;
  static const mutations = 2;
  static const history = 4;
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

  static List<ProposalAction> decide(
    List<ProposalState> states,
    int removed,
    int room,
  ) {
    final n = states.length;
    if (n > 20 || removed >> n != 0 || room < 0 || room > 4096) {
      throw ArgumentError('Invalid contact page');
    }
    final page = _native;
    if (page == null) {
      // Compatibility with builds predating this optional entry point.
      return List.generate(n, (i) {
        final state = states[i];
        if (state == ProposalState.protected) return ProposalAction.keep;
        if ((removed & (1 << i)) != 0) {
          return state == ProposalState.vacant
              ? ProposalAction.remember
              : ProposalAction.withdraw;
        }
        if (state == ProposalState.vacant) {
          return room-- > 0 ? ProposalAction.propose : ProposalAction.keep;
        }
        return state == ProposalState.currentPreferred
            ? ProposalAction.keep
            : ProposalAction.revise;
      }, growable: false);
    }
    var packed = 0;
    for (var i = 0; i < n; i++) {
      packed |= states[i].index << (3 * i);
    }
    final result = page(n, packed, removed, room);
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

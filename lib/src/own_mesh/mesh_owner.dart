import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../native_library.dart' show conestNativeLibraryCandidates;
import '../transfer/gateway_election.dart' show RouteScore;

typedef _NativeBudget =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Budget = int Function(int, int, int, int, int, int);
typedef _NativeOwner = Int64 Function(Int64, Int64);
typedef _Owner = int Function(int, int);
typedef _TurnNative =
    Int64 Function(Int64, Int64, Double, Int64, Int64, Int64, Int64, Int64);
typedef _Turn = int Function(int, int, double, int, int, int, int, int);
typedef _BurstNative =
    Int64 Function(
      Int64,
      Int64,
      Double,
      Int64,
      Int64,
      Int64,
      Int64,
      Int64,
      Int64,
    );
typedef _Burst = int Function(int, int, double, int, int, int, int, int, int);

typedef _WindowNative =
    Int64 Function(
      Pointer<Int64>,
      UintPtr,
      UintPtr,
      Int64,
      Int64,
      Double,
      Int64,
      Int64,
      Int64,
    );
typedef _Window =
    int Function(Pointer<Int64>, int, int, int, int, double, int, int, int);
typedef _ChangeNative =
    Double Function(
      Pointer<Int64>,
      UintPtr,
      Int64,
      Int64,
      Int64,
      Int64,
      Double,
    );
typedef _Change =
    double Function(Pointer<Int64>, int, int, int, int, int, double);

typedef _BytesNative =
    Int64 Function(
      Pointer<Int64>,
      UintPtr,
      UintPtr,
      Int64,
      Int64,
      Int64,
      Double,
      Int64,
      Int64,
      Int64,
    );
typedef _Bytes =
    int Function(
      Pointer<Int64>,
      int,
      int,
      int,
      int,
      int,
      double,
      int,
      int,
      int,
    );

typedef _ForwardNative =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Forward = int Function(int, int, int, int, int, int, int);
typedef _FrameNative = Int64 Function(Int64, Int64, Int64);
typedef _Frame = int Function(int, int, int);
typedef _ReachNative = Int64 Function(Int64, Int64, Int64, Int64);
typedef _Reach = int Function(int, int, int, int);

/// A recent sibling report may explicitly lack a route to this target.
typedef ReachEvidence = ({bool reported, Duration? heardAgo});

enum SessionCarrier { xmpp, matrix, email }

enum RadioAction { refuse, open, wait, release, handoff, quarantine }

enum PrivatePathAction {
  refuse,
  probe,
  answer,
  relayAnswer,
  ready,
  carry,
  admit,
}

enum PrivatePathPhase { probe, answer, carry }

enum PrivatePathState { absent, waiting, ready, spent }

enum ForwardSide { destination, request, reply }

/// Per-network account slots are opaque LRU ordinals. No address, login,
/// credential or device identifier crosses the native boundary.
abstract final class MeshOwner {
  static const capacity = 16;
  static const refused = -1;
  static const reuse = 0;
  static const vacant = 1;
  static const retireBase = 2;

  static final _native = _load();
  static bool get isNative => _native != null;

  static bool get isRetireNative => _native?.retire != null;

  static bool get isTurnNative => _native?.turn != null;

  static bool get isBurstNative => _native?.burst != null;

  static bool get isSessionNative => _native?.session != null;

  static bool get isWindowNative => _native?.window != null;
  static bool get isQuotaChangeNative => _native?.change != null;
  static bool get isBytesNative => _native?.bytes != null;
  static bool get isLayoutNative => _native?.layout != null;
  static bool get isBindingsNative => _native?.bindings != null;
  static bool get isExtendedBindingsNative => (_native?.bindingSlots ?? 0) >= 6;
  static bool get isBotBindingsNative => _native?.bindingSlots == 8;
  static bool get isForwardNative => _native?.forward != null;
  static bool get isFrameNative => _native?.frame != null;
  static bool get isReachNative => _native?.reach != null;
  static bool get isRadioSessionNative => _native?.radio != null;
  static bool get isPrivatePathNative => _native?.path != null;
  static bool get isWithdrawalNative => _native?.withdraw != null;
  static bool get isIngressNative => _native?.ingress != null;
  static bool get isPeerNative => _native?.peer != null;

  static ({
    _Budget budget,
    _Owner owner,
    _Budget? retire,
    _Turn? turn,
    _Burst? burst,
    _Owner? session,
    _Window? window,
    _Change? change,
    _Bytes? bytes,
    _Budget? layout,
    _Budget? bindings,
    int bindingSlots,
    _Forward? forward,
    _Frame? frame,
    _Reach? reach,
    _Reach? path,
    _Frame? radio,
    _Owner? withdraw,
    _Budget? ingress,
    _Owner? peer,
  })?
  _load() {
    const budgetName = 'conest_mesh_budget_v1';
    const ownerName = 'conest_mesh_owner_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      final available = library.providesSymbol(budgetName);
      if (available != library.providesSymbol(ownerName)) {
        throw StateError('Incomplete mesh ownership ABI');
      }
      if (!available) return null;
      final budget = library.lookupFunction<_NativeBudget, _Budget>(
        budgetName,
        isLeaf: true,
      );
      final owner = library.lookupFunction<_NativeOwner, _Owner>(
        ownerName,
        isLeaf: true,
      );
      if (budget(16, 0, 1, 2, 4, 8) != 6 ||
          budget(16, 0, 1, 2, 4, 65528) != refused ||
          budget(0, 0, 0, 0, 0, 0) != vacant ||
          budget(1, 1, 0, 0, 0, 0) != reuse ||
          owner(31, -1) != 1 ||
          owner(31, 2) != 2 ||
          owner(23, 2) != 0 ||
          owner(31, 3) != -2) {
        throw StateError('Mesh ownership ABI mismatch');
      }
      const peerName = 'conest_mesh_peer_v1';
      final peer = library.providesSymbol(peerName)
          ? library.lookupFunction<_NativeOwner, _Owner>(peerName, isLeaf: true)
          : null;
      if (peer != null &&
          (peer(515, 1) != 1 ||
              peer(523, 1) != 0 ||
              peer(463, 1) != 1 ||
              peer(463, 2) != 0 ||
              peer(1024, 1) != -2)) {
        throw StateError('Mesh peer ABI mismatch');
      }
      const ingressName = 'conest_mesh_ingress_v1';
      final ingress = library.providesSymbol(ingressName)
          ? library.lookupFunction<_NativeBudget, _Budget>(
              ingressName,
              isLeaf: true,
            )
          : null;
      if (ingress != null &&
          (ingress(5, 5, 59999999, 0, 60, 60) != -1 ||
              ingress(5, 6, 59999999, 0, 600, 60) != 1 ||
              ingress(5, 5, 59999999, 1, 1, 0) != -1)) {
        throw StateError('Carrier ingress ABI mismatch');
      }
      const withdrawalName = 'conest_mesh_withdraw_v1';
      final withdraw = library.providesSymbol(withdrawalName)
          ? library.lookupFunction<_NativeOwner, _Owner>(
              withdrawalName,
              isLeaf: true,
            )
          : null;
      if (withdraw != null &&
          (withdraw(192, 1) != 14 ||
              withdraw(135, 4) != 3 ||
              withdraw(64, 1) != 0 ||
              withdraw(9, 1) != -2)) {
        throw StateError('Carrier withdrawal ABI mismatch');
      }
      const retireName = 'conest_mesh_retire_v1';
      final retire = library.providesSymbol(retireName)
          ? library.lookupFunction<_NativeBudget, _Budget>(
              retireName,
              isLeaf: true,
            )
          : null;
      if (retire != null &&
          (retire(0, 0, 0, 0, 1, 7) != 0 ||
              retire(0, 0, 0, 2, 5, 0) != 6 ||
              retire(0, 0, 0, 0, 8, 0) != -2)) {
        throw StateError('Mesh session ABI mismatch');
      }
      const turnName = 'conest_mesh_turn_v1';
      final turn = library.providesSymbol(turnName)
          ? library.lookupFunction<_TurnNative, _Turn>(turnName, isLeaf: true)
          : null;
      if (turn != null &&
          (turn(100, 25, 0.25, 0, 0, 0, 0, 1) != 150 ||
              turn(100, -25, 0.25, 25, 0, 10, 3, 0) != 155 ||
              turn(100, 25, 0, 0, 0, 10, -1, 0) != -1)) {
        throw StateError('Carrier turn ABI mismatch');
      }
      const burstName = 'conest_mesh_turn_v2';
      final burst = library.providesSymbol(burstName)
          ? library.lookupFunction<_BurstNative, _Burst>(
              burstName,
              isLeaf: true,
            )
          : null;
      if (burst != null &&
          (burst(100, 25, 2.25, 0, 0, 0, 0, 2, 4) != 50 ||
              burst(100, 1000, 0, 0, 0, 0, 0, 3, 2) != 200 ||
              burst(100, 25, 2.25, 0, 0, 0, 0, 2, 0) != -1)) {
        throw StateError('Carrier burst ABI mismatch');
      }
      const sessionName = 'conest_mesh_session_v1';
      final session = library.providesSymbol(sessionName)
          ? library.lookupFunction<_NativeOwner, _Owner>(
              sessionName,
              isLeaf: true,
            )
          : null;
      if (session != null &&
          (session(1, 7) != 1 ||
              session(4, 7) != 0 ||
              session(2, 11) != 0 ||
              session(2, 27) != 1 ||
              session(4, 31) != -2)) {
        throw StateError('Carrier session ABI mismatch');
      }
      const windowName = 'conest_mesh_window_v1';
      final window = library.providesSymbol(windowName)
          ? library.lookupFunction<_WindowNative, _Window>(windowName)
          : null;
      if (window != null) {
        final slots = calloc<Int64>(3);
        try {
          slots[1] = 40;
          slots[2] = 50;
          if (window(slots, 3, 4, 10, 0, 0.5, 0, 60, 2) != 65 ||
              slots[0] != 125 ||
              slots[1] != 100 ||
              slots[2] != 110) {
            throw StateError('Rolling quota ABI mismatch');
          }
        } finally {
          calloc.free(slots);
        }
      }
      const changeName = 'conest_mesh_quota_change_v1';
      final change = library.providesSymbol(changeName)
          ? library.lookupFunction<_ChangeNative, _Change>(changeName)
          : null;
      if (change != null) {
        final rows = calloc<Int64>(8);
        try {
          rows.asTypedList(8).setAll(2, const [100, 4, 10, 2, 0, 1]);
          if (change(rows, 3, 20, 3, 4, 100, 5) != 1.5 ||
              rows[0] != 3 ||
              change(rows, 3, 0, 3, 4, 100, 5) != -1) {
            throw StateError('Carrier quota change ABI mismatch');
          }
        } finally {
          calloc.free(rows);
        }
      }
      const botName = 'conest_mesh_bindings_v3';
      const extendedName = 'conest_mesh_bindings_v2';
      const originalName = 'conest_mesh_bindings_v1';
      final (bindingsName, bindingSlots) = library.providesSymbol(botName)
          ? (botName, 8)
          : library.providesSymbol(extendedName)
          ? (extendedName, 6)
          : (originalName, library.providesSymbol(originalName) ? 4 : 0);
      final bindings = bindingSlots != 0
          ? library.lookupFunction<_NativeBudget, _Budget>(
              bindingsName,
              isLeaf: true,
            )
          : null;
      if (bindings != null &&
          (bindings(0, 0, 0, 0, 3, 8) != (3 << bindingSlots) ||
              bindings(0, 1, 0, 8, 3, 8) != (2 << bindingSlots | 9) ||
              bindings(16, 0, 0, 32, 3, 8) !=
                  (bindingSlots >= 6 ? (3 << bindingSlots | 48) : -1) ||
              bindings(0, 64, 128, 0, 3, 8) != (bindingSlots == 8 ? 960 : -1) ||
              bindings(0, 257, 0, 8, 3, 8) != -1)) {
        throw StateError('Carrier binding ABI mismatch');
      }
      const layoutName = 'conest_mesh_layout_v1';
      final layout = library.providesSymbol(layoutName)
          ? library.lookupFunction<_NativeBudget, _Budget>(
              layoutName,
              isLeaf: true,
            )
          : null;
      if (layout != null &&
          (layout(4096, 4096, 102, 152, 148, 450) != 165 ||
              layout(4096, 4096, 102, 152, 148, 452) != 166 ||
              layout(4096, 4096, 102, 152, 148, 456) != 167 ||
              layout(4097, 4096, 102, 152, 148, 450) != -1)) {
        throw StateError('Radio layout ABI mismatch');
      }
      const bytesName = 'conest_mesh_bytes_v1';
      final bytes = library.providesSymbol(bytesName)
          ? library.lookupFunction<_BytesNative, _Bytes>(bytesName)
          : null;
      if (bytes != null) {
        final rows = calloc<Int64>(8);
        try {
          rows.asTypedList(8).setAll(0, const [60, 10, 0, 6, 3, 6, 3, 6]);
          if (bytes(rows, 4, 1, 10, 10, 0, 0.5, 0, 60, 2) != 180 ||
              rows[2] != 120 ||
              rows[4] != 180 ||
              rows[6] != 240) {
            throw StateError('Airtime quota ABI mismatch');
          }
        } finally {
          calloc.free(rows);
        }
      }
      const forwardName = 'conest_mesh_forward_v1';
      final forward = library.providesSymbol(forwardName)
          ? library.lookupFunction<_ForwardNative, _Forward>(
              forwardName,
              isLeaf: true,
            )
          : null;
      if (forward != null &&
          (forward(2, 1, 0, 0, 1, 0, 0) != 0 ||
              forward(2, 2, 500, 500, 1, 0, 0) != 0 ||
              forward(2, 2, 3, 200, 40, 1, 2) != ((4 << 32) | 240) ||
              forward(2, 3, 500, 500, 40, 1, 2) !=
                  ((1 << 48) | (1 << 32) | 40))) {
        throw StateError('Forward quota ABI mismatch');
      }
      const frameName = 'conest_mesh_forward_frame_v1';
      final frame = library.providesSymbol(frameName)
          ? library.lookupFunction<_FrameNative, _Frame>(
              frameName,
              isLeaf: true,
            )
          : null;
      if (frame != null &&
          (frame(47, 42, 43) != 43 ||
              frame(207, maxEnvelopeBytes, 0) != -maxEnvelopeBytes ||
              frame(207, 42, 1) != 0 ||
              frame(47, maxEnvelopeBytes + 1, 42) != 0 ||
              frame(47, 42, maxEnvelopeBytes + 1) != 0)) {
        throw StateError('Forward frame ABI mismatch');
      }
      const reachName = 'conest_mesh_reach_v1';
      final reach = library.providesSymbol(reachName)
          ? library.lookupFunction<_ReachNative, _Reach>(
              reachName,
              isLeaf: true,
            )
          : null;
      if (reach != null &&
          (reach(15, 1, 2, 2000001) != 2000001 ||
              reach(15, 2, 2, 2000001) != -2 ||
              reach(15, 0, -1, 1) != -2 ||
              reach(7, 0, 0, 1) != -1)) {
        throw StateError('Sibling reach ABI mismatch');
      }
      const radioName = 'conest_mesh_radio_session_v1';
      final radio = library.providesSymbol(radioName)
          ? library.lookupFunction<_FrameNative, _Frame>(
              radioName,
              isLeaf: true,
            )
          : null;
      if (radio != null &&
          (radio(0, 0, 0) != RadioAction.open.index ||
              radio(1, capacity, 2) != RadioAction.wait.index ||
              radio(29, 1, 0) != RadioAction.release.index ||
              radio(29, 1, 1) != RadioAction.handoff.index ||
              radio(13, 1, 1) != RadioAction.quarantine.index ||
              radio(21, 1, 1) != RadioAction.refuse.index)) {
        throw StateError('Radio session ABI mismatch');
      }
      const pathName = 'conest_mesh_private_path_v1';
      final pathStep = library.providesSymbol(pathName)
          ? library.lookupFunction<_ReachNative, _Reach>(pathName, isLeaf: true)
          : null;
      if (pathStep != null &&
          (pathStep(0x10120, 0x70210, 0, 1) != PrivatePathAction.probe.index ||
              pathStep(0xb2125, 0x70210, 0, 1) !=
                  PrivatePathAction.relayAnswer.index ||
              pathStep(0xb012a, 0x70210, 0, 1) !=
                  PrivatePathAction.carry.index ||
              pathStep(0xb012a, 0x50210, 0, 1) !=
                  PrivatePathAction.refuse.index)) {
        throw StateError('Private route ABI mismatch');
      }
      return (
        budget: budget,
        owner: owner,
        retire: retire,
        turn: turn,
        burst: burst,
        session: session,
        window: window,
        change: change,
        bytes: bytes,
        layout: layout,
        bindings: bindings,
        bindingSlots: bindingSlots,
        forward: forward,
        frame: frame,
        reach: reach,
        path: pathStep,
        radio: radio,
        withdraw: withdraw,
        ingress: ingress,
        peer: peer,
      );
    }
    return null;
  }

  /// Older engines retain direct forwarding. Only a matching portable
  /// policy can admit a new negotiated path between account devices.
  static PrivatePathAction privatePath({
    required List<int> members,
    required int authorized,
    required int local,
    required int sender,
    required SessionCarrier carrier,
    required PrivatePathPhase phase,
    required PrivatePathState state,
    required int witnesses,
    required int retained,
    required Duration elapsed,
    required int bytes,
  }) {
    final check = _native?.path;
    if (check == null ||
        members.isEmpty ||
        members.length > 4 ||
        authorized < 0 ||
        authorized > 65535 ||
        local < 0 ||
        local >= capacity ||
        sender < 0 ||
        sender >= capacity ||
        witnesses < 0 ||
        witnesses > 7 ||
        retained < 0 ||
        retained > 63) {
      return PrivatePathAction.refuse;
    }
    var slots = authorized << 16;
    for (var i = 0; i < members.length; i++) {
      final member = members[i];
      if (member < 0 || member >= capacity) return PrivatePathAction.refuse;
      slots |= member << (4 * i);
    }
    final flags =
        phase.index |
        (state.index << 2) |
        ((members.length - 1) << 4) |
        (carrier.index << 6) |
        (local << 8) |
        (sender << 12) |
        (witnesses << 16) |
        (retained << 19);
    final result = check(flags, slots, elapsed.inMicroseconds, bytes);
    return result < 0 || result >= PrivatePathAction.values.length
        ? PrivatePathAction.refuse
        : PrivatePathAction.values[result];
  }

  /// Own an opening or live resource until the same holder finishes
  /// closing it. An uncertain release cannot be cleared by a timeout.
  static RadioAction radioSession({
    required int resources,
    required int waiting,
    required bool held,
    required bool uncertain,
    bool finished = false,
    bool current = false,
    bool confirmed = false,
  }) {
    final check = _native?.radio;
    if (check == null) {
      if (resources < 0 ||
          resources > capacity ||
          waiting < 0 ||
          waiting > 3 ||
          uncertain ||
          (held && resources == 0) ||
          (!held && waiting != 0)) {
        return RadioAction.refuse;
      }
      if (finished) {
        if (!held || !current) return RadioAction.refuse;
        if (!confirmed) return RadioAction.quarantine;
        return waiting == 0 ? RadioAction.release : RadioAction.handoff;
      }
      if (current || confirmed) return RadioAction.refuse;
      if (held && waiting < 3) return RadioAction.wait;
      if (!held && resources < capacity) return RadioAction.open;
      return RadioAction.refuse;
    }
    final flags =
        (held ? 1 : 0) |
        (uncertain ? 2 : 0) |
        (finished ? 4 : 0) |
        (current ? 8 : 0) |
        (confirmed ? 16 : 0);
    final action = check(flags, resources, waiting);
    return action < 0 || action >= RadioAction.values.length
        ? RadioAction.refuse
        : RadioAction.values[action];
  }

  static const ReachEvidence noReport = (reported: false, heardAgo: null);
  static const ReachEvidence _unheard = (reported: true, heardAgo: null);

  /// Ages retain microsecond precision across the freshness boundary.
  /// Only the origin's own measurement was rounded to whole seconds.
  static ReachEvidence reach({
    required bool contactsAllowed,
    required bool currentLink,
    required bool confirmed,
    required bool samePairing,
    required Duration elapsed,
    required int? heardSeconds,
  }) {
    if (heardSeconds != null && heardSeconds < 0) return noReport;
    final check = _native?.reach;
    const window = RouteScore.reachWindow;
    if (check == null) {
      if (!contactsAllowed ||
          !currentLink ||
          !confirmed ||
          !samePairing ||
          elapsed.isNegative ||
          elapsed > window ||
          (heardSeconds != null && heardSeconds > 86400)) {
        return noReport;
      }
      if (heardSeconds == null) return _unheard;
      final age = elapsed + Duration(seconds: heardSeconds);
      return age <= window ? (reported: true, heardAgo: age) : _unheard;
    }
    final flags =
        (contactsAllowed ? 1 : 0) |
        (currentLink ? 2 : 0) |
        (confirmed ? 4 : 0) |
        (samePairing ? 8 : 0);
    final age = check(
      flags,
      elapsed.inMicroseconds,
      heardSeconds ?? -1,
      window.inMicroseconds,
    );
    if (age == -2) return _unheard;
    if (age < 0 || age > window.inMicroseconds) return noReport;
    return (reported: true, heardAgo: Duration(microseconds: age));
  }

  /// Resolve private holder, contact and public hint permissions from
  /// locally checked facts. No address or identifier crosses the ABI.
  static bool forwardAllowed(
    ForwardSide side, {
    required bool known,
    required bool active,
    required bool sibling,
    required bool listed,
    required bool revoked,
    required bool removed,
    required bool currentLink,
    required bool localConfirmed,
    required bool sharing,
    required bool consent,
  }) {
    final check = _native?.peer;
    if (check == null) {
      if (revoked || sibling != listed) return false;
      if (!known) return side == ForwardSide.destination && !listed && !removed;
      if (!active || (sibling && !currentLink)) return false;
      if (side == ForwardSide.destination) return true;
      if (sibling && (!localConfirmed || !sharing)) return false;
      return consent || (sibling && side == ForwardSide.request);
    }
    final flags =
        (known ? 1 : 0) |
        (active ? 2 : 0) |
        (sibling ? 4 : 0) |
        (listed ? 8 : 0) |
        (revoked ? 16 : 0) |
        (removed ? 32 : 0) |
        (currentLink ? 64 : 0) |
        (localConfirmed ? 128 : 0) |
        (sharing ? 256 : 0) |
        (consent ? 512 : 0);
    return check(flags, side.index) == 1;
  }

  static int? ingressWindow({
    required int origin,
    required int tick,
    required int phase,
    required int prior,
    required int total,
    required int endpoint,
  }) {
    final plan = _native?.ingress;
    if (plan != null) {
      final window = plan(origin, tick, phase, prior, total, endpoint);
      return window < 0 || window < prior ? null : window;
    }
    const minute = Duration.microsecondsPerMinute;
    if (origin < 0 ||
        tick < origin ||
        phase < 0 ||
        phase >= minute ||
        prior < 0 ||
        endpoint < 0 ||
        endpoint > 60 ||
        endpoint > total ||
        total > 600) {
      return null;
    }
    final elapsed = tick - origin;
    final window = elapsed ~/ minute + (elapsed % minute + phase) ~/ minute;
    if (window < prior ||
        (window == prior && (endpoint == 60 || total == 600))) {
      return null;
    }
    return window;
  }

  /// A carrier withdrawal can retain existing work on unaffected routes.
  /// Never restore a route removed by an earlier review or a relink.
  static int retainedGrants({
    required int enabled,
    required int disabled,
    required bool keepLegacy,
    required bool sameLink,
    required int withdrawn,
  }) {
    if ((enabled | disabled) & ~7 != 0 ||
        enabled & disabled != 0 ||
        (withdrawn != 1 && withdrawn != 2 && withdrawn != 4)) {
      return 0;
    }
    final plan = _native?.withdraw;
    if (plan == null) {
      if (!sameLink) return 0;
      return (keepLegacy ? 15 & ~disabled : enabled) & ~withdrawn;
    }
    final kept = plan(
      enabled | (disabled << 3) | (keepLegacy ? 64 : 0) | (sameLink ? 128 : 0),
      withdrawn,
    );
    return sameLink &&
            kept & (~15 | disabled | withdrawn) == 0 &&
            (keepLegacy || kept & ~enabled == 0)
        ? kept
        : 0;
  }

  /// The registered SDK owner is the only login allowed to rotate a token
  /// without a new grant. The turn still pins the exact session incarnation.
  static bool sessionCurrent(
    SessionCarrier carrier, {
    required bool samePrincipal,
    required bool sameDevice,
    required bool sameLogin,
    required bool sameServer,
    bool sdkOwned = false,
  }) {
    final session = _native?.session;
    if (session == null) {
      return samePrincipal &&
          sameDevice &&
          (sameServer || carrier == SessionCarrier.xmpp) &&
          (sdkOwned ? carrier == SessionCarrier.matrix : sameLogin);
    }
    final bit = switch (carrier) {
      SessionCarrier.xmpp => 1,
      SessionCarrier.matrix => 2,
      SessionCarrier.email => 4,
    };
    final facts =
        (samePrincipal ? 1 : 0) |
        (sameDevice ? 2 : 0) |
        (sameLogin ? 4 : 0) |
        (sameServer ? 8 : 0) |
        (sdkOwned ? 16 : 0);
    return session(bit, facts) == 1;
  }

  static const maxForwardCount = 500;
  static const maxForwardBytes = 8 * 1024 * 1024;
  static const maxEnvelopeBytes = 64 * 1024;

  /// Validate a frame at admission and again before dispatch. The vault
  /// stores normalized envelopes. Only a new request has an original
  /// encoding to charge, and a reply can use no supplied routing hints.
  static ({bool reply, int bytes})? forwardFrame({
    required bool sealed,
    required bool supported,
    required bool addressed,
    required bool recipientMatches,
    required bool toSender,
    required bool fromSender,
    required bool returnEndpoint,
    required bool hintsEmpty,
    required int wire,
    int received = 0,
  }) {
    final plan = _native?.frame;
    if (plan != null) {
      final flags =
          (sealed ? 1 : 0) |
          (supported ? 2 : 0) |
          (addressed ? 4 : 0) |
          (recipientMatches ? 8 : 0) |
          (toSender ? 16 : 0) |
          (fromSender ? 32 : 0) |
          (returnEndpoint ? 64 : 0) |
          (hintsEmpty ? 128 : 0);
      final size = plan(flags, wire, received);
      if (size == 0 || size < -maxEnvelopeBytes || size > maxEnvelopeBytes) {
        return null;
      }
      return (reply: size < 0, bytes: size.abs());
    }
    if (!sealed ||
        !supported ||
        !addressed ||
        !recipientMatches ||
        toSender ||
        wire <= 0 ||
        wire > maxEnvelopeBytes ||
        received < 0 ||
        received > maxEnvelopeBytes) {
      return null;
    }
    if (fromSender) {
      return (reply: false, bytes: received > wire ? received : wire);
    }
    return returnEndpoint && hintsEmpty && received == 0
        ? (reply: true, bytes: wire)
        : null;
  }

  /// A committed envelope and its account usage share a vault write.
  /// Only a newer UTC day can open another allowance.
  static ({int count, int bytes, bool rollover})? forward({
    required int priorDay,
    required int day,
    required int count,
    required int bytes,
    required int size,
    required int senderPending,
    required int totalPending,
  }) {
    final plan = _native?.forward;
    if (plan != null) {
      final result = plan(
        priorDay,
        day,
        count,
        bytes,
        size,
        senderPending,
        totalPending,
      );
      if (result <= 0 || result >> 49 != 0) return null;
      return (
        count: (result >> 32) & 0xffff,
        bytes: result & 0xffffffff,
        rollover: result >> 48 != 0,
      );
    }
    if (day > 100000000 ||
        priorDay < 0 ||
        priorDay > day ||
        count < 0 ||
        count > maxForwardCount ||
        bytes < count ||
        bytes > maxForwardBytes ||
        bytes > count * maxEnvelopeBytes ||
        size < 1 ||
        size > maxEnvelopeBytes ||
        senderPending < 0 ||
        senderPending >= 50 ||
        totalPending >= 500 ||
        senderPending > totalPending) {
      return null;
    }
    final fresh = day != priorDay;
    final nextCount = fresh ? 1 : count + 1;
    final nextBytes = fresh ? size : bytes + size;
    if (nextCount > maxForwardCount || nextBytes > maxForwardBytes) return null;
    return (count: nextCount, bytes: nextBytes, rollover: fresh);
  }

  static const maxDelay = 0x7fffffffffffffff;

  static const maxProjection = 4096;

  /// Forecast a bounded batch of unit-cost turns. Each slot contains the
  /// remaining wait before that quota unit is free. Reusing the earliest
  /// slot puts its new release at the back of the rolling window.
  static int windowWait({
    required List<int> releases,
    required int frames,
    required int gap,
    required int elapsed,
    required double tokens,
    required int rest,
    required int window,
    required int burst,
  }) {
    final quota = releases.length;
    if (quota < 1 ||
        quota > maxProjection ||
        frames < 1 ||
        frames > maxProjection) {
      throw StateError('Invalid quota forecast size');
    }
    final plan = _native?.window;
    if (plan != null) {
      final slots = calloc<Int64>(quota);
      try {
        slots.asTypedList(quota).setAll(0, releases);
        final delay = plan(
          slots,
          quota,
          frames,
          gap,
          elapsed,
          tokens,
          rest,
          window,
          burst,
        );
        if (delay < 0) throw StateError('Invalid quota forecast');
        return delay;
      } finally {
        calloc.free(slots);
      }
    }
    final pace = _Pacer(gap, elapsed, tokens, rest, window, burst);
    final slots = List<int>.of(releases, growable: false);
    var previous = 0;
    for (final delay in slots) {
      if (delay < previous || delay > window) {
        throw StateError('Invalid quota forecast');
      }
      previous = delay;
    }
    for (var index = 0; index < frames; index++) {
      final slot = index % quota;
      slots[slot] = pace.issue(slots[slot]);
    }
    return pace.at;
  }

  /// Bits in order are MeshCore, Meshtastic, Reticulum, Nostr, Bluetooth and Tor.
  /// With [includeBots], Telegram and Discord occupy the next two bits.
  /// Only local comparison results cross the boundary.
  static ({int retire, int preferences}) localBindings({
    required int presence,
    required int principal,
    required int endpoint,
    required int network,
    required int preferences,
    required int cursor,
    bool includeBots = false,
  }) {
    if ((presence | principal) & ~(includeBots ? 255 : 63) != 0 ||
        endpoint & ~(includeBots ? 199 : 7) != 0 ||
        network & ~44 != 0 ||
        preferences & ~3 != 0 ||
        cursor & ~8 != 0) {
      throw StateError('Invalid carrier binding mask');
    }
    final plan = _native?.bindings;
    if (plan != null) {
      final shift = _native!.bindingSlots;
      final known = (1 << shift) - 1;
      final result = plan(
        presence & known,
        principal & known,
        endpoint & known,
        network & known,
        preferences,
        cursor,
      );
      if (result < 0 || result >> shift > 3) {
        throw StateError('Invalid carrier binding mask');
      }
      // Older libraries still select their own sessions and both radio
      // preferences. Only changed slots beyond their range retire locally.
      final extra = (presence | principal | endpoint | network) & ~known;
      return (retire: (result & known) | extra, preferences: result >> shift);
    }
    final retire = presence | principal | endpoint | network;
    return (retire: retire, preferences: preferences & ~retire);
  }

  /// Number of frames and leading full chunks in a group of three. Each
  /// remaining chunk gives up one base64 quartet (three input bytes).
  static ({int count, int leading}) radioLayout({
    required int length,
    required int limit,
    required int chunk,
    required int full,
    required int short,
    required int quota,
  }) {
    final choose = _native?.layout;
    if (choose != null) {
      final result = choose(length, limit, chunk, full, short, quota);
      if (result < 0 || result > 1023 || result & 3 == 0 || result >> 2 == 0) {
        throw StateError('Invalid radio layout');
      }
      return (count: result >> 2, leading: result & 3);
    }
    if (limit < 1 ||
        limit > 0xffffffff ||
        chunk < 1 ||
        chunk > limit ||
        length < 1 ||
        length > limit ||
        full < 1 ||
        full > 0xffffffff ||
        short < 1 ||
        short > 0xffffffff ||
        quota < 1) {
      throw StateError('Invalid radio layout');
    }
    final original = (count: (length - 1) ~/ chunk + 1, leading: 3);
    if (original.count > 255) throw StateError('Invalid radio layout');
    if (chunk <= 3 ||
        original.count <= 3 ||
        full <= short ||
        3 * full <= quota ||
        full + 2 * short > quota) {
      return original;
    }
    final leading = 2 * full + short <= quota ? 2 : 1;
    final stride = chunk * 3 - (3 - leading) * 3;
    final groups = (length - 1) ~/ stride;
    final remaining = length - groups * stride;
    final count =
        groups * 3 +
        (remaining <= chunk
            ? 1
            : remaining <= 2 * chunk - (leading == 1 ? 3 : 0)
            ? 2
            : 3);
    if (count > 255 || count > (limit - 1) ~/ chunk + 1) return original;
    return (count: count, leading: leading);
  }

  /// Pack only relative release times, inter-frame pauses and byte counts.
  /// Rows are consumed in order and reused for new expiries. Neither path
  /// needs a per-byte ring or copies any frame data.
  static int byteWait({
    required Iterable<(int, int)> rows,
    required int spent,
    required int pending,
    required int quota,
    required int gap,
    required int elapsed,
    required double tokens,
    required int rest,
    required int window,
    required int burst,
  }) {
    if (spent < 0 ||
        spent > maxProjection ||
        pending < 1 ||
        pending > maxProjection ||
        quota <= 0) {
      throw StateError('Invalid airtime forecast size');
    }
    final plan = _native?.bytes;
    final length = (spent + pending) * 2;
    final scratch = plan != null ? calloc<Int64>(length) : null;
    try {
      final ledger = scratch?.asTypedList(length) ?? Int64List(length);
      var write = 0;
      for (final (delay, cost) in rows) {
        if (write == length) throw StateError('Excess airtime rows');
        ledger[write++] = delay;
        ledger[write++] = cost;
      }
      if (write != length) throw StateError('Missing airtime rows');
      if (plan != null) {
        final wait = plan(
          scratch!,
          spent + pending,
          spent,
          quota,
          gap,
          elapsed,
          tokens,
          rest,
          window,
          burst,
        );
        if (wait < 0) throw StateError('Invalid airtime forecast');
        return wait;
      }
      final pace = _Pacer(gap, elapsed, tokens, rest, window, burst);
      var previous = 0;
      var used = 0;
      var head = 0;
      for (var i = 0; i < length; i += 2) {
        final delay = ledger[i];
        final cost = ledger[i + 1];
        if (delay < 0 || cost < 1 || cost > quota) {
          throw StateError('Invalid airtime forecast');
        }
        if (i < spent * 2) {
          if (delay < previous || delay > window || used > quota - cost) {
            throw StateError('Invalid airtime ledger');
          }
          previous = delay;
        } else {
          if (i == spent * 2 && delay != 0) {
            throw StateError('Invalid initial pause');
          }
          var earliest = pace.after(delay);
          while (used > quota - cost) {
            if (ledger[head] > earliest) earliest = ledger[head];
            used -= ledger[head + 1];
            head += 2;
          }
          ledger[i] = pace.issue(earliest);
        }
        used += cost;
      }
      return pace.at;
    } finally {
      if (scratch != null) calloc.free(scratch);
    }
  }

  /// Carry recent turns and fractional credit into a new quota for the
  /// same account. Only age and cost cross the native boundary.
  static ({int spent, double tokens}) quotaChange({
    required List<(int, int)> rows,
    required int gap,
    required int burst,
    required int quota,
    required int window,
    required double tokens,
  }) {
    if (rows.length > maxProjection ||
        gap <= 0 ||
        burst < 1 ||
        burst > maxProjection ||
        quota < 1 ||
        quota > maxProjection ||
        window <= 0 ||
        tokens < 0 ||
        !tokens.isFinite) {
      throw StateError('Invalid quota change');
    }
    final plan = _native?.change;
    if (plan != null) {
      final size = 2 + rows.length * 2;
      final data = calloc<Int64>(size);
      try {
        final words = data.asTypedList(size);
        var index = 2;
        for (final (age, cost) in rows) {
          words[index++] = age;
          words[index++] = cost;
        }
        final credit = plan(
          data,
          rows.length,
          gap,
          burst,
          quota,
          window,
          tokens,
        );
        if (!credit.isFinite ||
            credit < 0 ||
            credit > burst ||
            credit > tokens ||
            words[0] < 0 ||
            words[0] > quota) {
          throw StateError('Invalid quota change');
        }
        return (spent: words[0], tokens: credit);
      } finally {
        calloc.free(data);
      }
    }
    var credit = tokens > burst ? burst.toDouble() : tokens;
    var spent = 0;
    var previous = 0;
    var remaining = burst;
    for (final (age, cost) in rows.reversed) {
      if (age < previous || cost < 1 || cost > maxProjection) {
        throw StateError('Invalid quota change');
      }
      previous = age;
      if (age < window) spent = (spent + cost).clamp(0, quota);
      final available = --remaining + age / gap;
      if (available < credit) credit = available;
    }
    return (spent: spent, tokens: credit < 0 ? 0.0 : credit);
  }

  /// Pure relative wait. Neither an estimate nor a failed queue replacement
  /// changes the bucket, provider wait, or rolling quota ledger.
  static int turn({
    required int gap,
    required int elapsed,
    required double tokens,
    required int rest,
    required int quotaWait,
    required int window,
    required int windows,
    required int ahead,
    int burst = 1,
  }) {
    if (burst < 1 || burst > 0xffffffff) {
      throw StateError('Invalid carrier burst capacity');
    }
    final needsBurst = burst > 1 && ahead > 0;
    final batch = _native?.burst;
    if (needsBurst && batch != null) {
      final delay = batch(
        gap,
        elapsed,
        tokens,
        rest,
        quotaWait,
        window,
        windows,
        ahead,
        burst,
      );
      if (delay < 0) throw StateError('Invalid carrier turn estimate');
      return delay;
    }
    final native = needsBurst ? null : _native?.turn;
    if (native != null) {
      final delay = native(
        gap,
        elapsed,
        tokens,
        rest,
        quotaWait,
        window,
        windows,
        ahead,
      );
      if (delay < 0) throw StateError('Invalid carrier turn estimate');
      return delay;
    }
    if (gap < 0 ||
        tokens < 0 ||
        !tokens.isFinite ||
        rest < 0 ||
        quotaWait < 0 ||
        window < 0 ||
        windows < 0 ||
        ahead < 0) {
      throw StateError('Invalid carrier turn estimate');
    }
    var first = 0;
    var partial = 0;
    if (rest > 0) {
      if (gap > maxDelay - rest) return maxDelay;
      first = rest + gap;
    } else if (gap > 0) {
      final refill = elapsed < 0 ? tokens : tokens + elapsed / gap;
      final available = refill > burst ? burst.toDouble() : refill;
      if (available < 1) first = ((1 - available) * gap).ceil();
      if (available > 1 && ahead > 0) {
        final whole = available.floor();
        if (whole > ahead) {
          ahead = 0;
        } else {
          ahead -= whole;
          partial = ((1 - (available - whole)) * gap).ceil();
        }
      }
    }
    var delay = first > quotaWait ? first : quotaWait;
    if (windows > 0) {
      if (window > (maxDelay - delay) ~/ windows) return maxDelay;
      delay += windows * window;
    }
    if (partial > maxDelay - delay) return maxDelay;
    delay += partial;
    if (ahead > 0 && gap > (maxDelay - delay) ~/ ahead) return maxDelay;
    return delay + ahead * gap;
  }

  /// Changes across XMPP, Matrix and email in that order. A session
  /// retirement never removes its provider's account budget.
  static int retire({
    required int presence,
    required int principal,
    required int device,
    required int login,
    required int server,
    required int cursor,
  }) {
    final local = presence | principal | device | login;
    if ((local | server | cursor) & ~7 != 0) {
      throw ArgumentError('Invalid mesh session mask');
    }
    final decide = _native?.retire;
    if (decide == null) return local | (server & 6);
    final mask = decide(presence, principal, device, login, server, cursor);
    if (mask & ~7 != 0 || mask & local != local) {
      throw StateError('Invalid mesh session decision');
    }
    return mask;
  }

  /// In a full book, protect the same account's wait and every busy
  /// candidate. A slot can only be retired in this network's own book.
  static int budget({
    required int occupied,
    required bool sameOwner,
    int outstanding = 0,
    int waiting = 0,
    int spent = 0,
    int throttled = 0,
  }) {
    final protected = outstanding | waiting | spent | throttled;
    if (occupied < 0 ||
        occupied > capacity ||
        (sameOwner && occupied == 0) ||
        protected < 0 ||
        protected >> occupied != 0) {
      throw ArgumentError('Invalid mesh budget table');
    }
    final decide = _native?.budget;
    if (decide == null) {
      // Compatibility with binaries predating the mesh planner.
      if (sameOwner) return reuse;
      if (occupied < capacity) return vacant;
      for (var i = 0; i < capacity; i++) {
        if (protected & (1 << i) == 0) return retireBase + i;
      }
      return refused;
    }
    final next = decide(
      occupied,
      sameOwner ? 1 : 0,
      outstanding,
      waiting,
      spent,
      throttled,
    );
    if (next == refused ||
        (next == reuse && sameOwner) ||
        (next == vacant && !sameOwner && occupied < capacity) ||
        (!sameOwner &&
            occupied == capacity &&
            next >= retireBase &&
            next < retireBase + capacity &&
            protected & (1 << (next - retireBase)) == 0)) {
      return next;
    }
    throw StateError('Unsafe mesh budget decision');
  }

  /// -1 means no explicit choice. 0, 1 and 2 mean off, merge and relay.
  static int mode({
    required bool currentLink,
    required bool supported,
    required bool ownerPresent,
    required bool ownerMatches,
    required bool keepLegacy,
    required int choice,
  }) {
    if (choice < -1 || choice > 2) return 0;
    final decide = _native?.owner;
    if (decide == null) {
      if (!currentLink || !supported || !ownerPresent) return 0;
      if (choice == -1) return keepLegacy ? 1 : 0;
      return ownerMatches ? choice : 0;
    }
    final flags =
        (currentLink ? 1 : 0) |
        (supported ? 2 : 0) |
        (ownerPresent ? 4 : 0) |
        (ownerMatches ? 8 : 0) |
        (keepLegacy ? 16 : 0);
    final mode = decide(flags, choice);
    if (mode < 0 || mode > 2) throw StateError('Invalid mesh owner decision');
    return mode;
  }
}

/// Compatibility pacing for binaries without the requested quota planner.
final class _Pacer {
  _Pacer(
    this.gap,
    int elapsed,
    double tokens,
    this.at,
    this.window,
    this.burst,
  ) {
    if (gap < 0 ||
        tokens < 0 ||
        !tokens.isFinite ||
        at < 0 ||
        window < 0 ||
        burst < 1 ||
        burst > 0xffffffff) {
      throw StateError('Invalid quota forecast');
    }
    if (at == 0 && gap > 0) {
      final refill = elapsed < 0 ? tokens : tokens + elapsed / gap;
      credit = refill > burst ? burst.toDouble() : refill;
    }
  }

  final int gap;
  final int window;
  final int burst;
  int at;
  double credit = 0;

  int after(int delay) =>
      delay > MeshOwner.maxDelay - at ? MeshOwner.maxDelay : at + delay;

  /// Consume a token and return the time when this frame's bytes expire.
  int issue(int earliest) {
    final ready = after(credit < 1 ? ((1 - credit) * gap).ceil() : 0);
    final issued = earliest > ready ? earliest : ready;
    if (gap > 0) {
      final refill = credit + (issued - at) / gap;
      credit = (refill > burst ? burst.toDouble() : refill) - 1;
      if (credit < 0) credit = 0;
    }
    at = issued;
    return after(window);
  }
}

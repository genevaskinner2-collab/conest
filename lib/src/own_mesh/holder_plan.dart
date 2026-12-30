import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;
import '../transfer/gateway_election.dart' show RouteScore;

typedef _Native =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Batch = int Function(int, int, int, int, int, int, int, int);
typedef _Planner = ({_Batch batch, bool honorsBusy});

/// An ordinal in the current signed account list. Each mask uses three bits
/// for XMPP, Matrix and email. No account or peer identifiers cross the ABI.
final class HolderCandidate {
  const HolderCandidate({
    required this.reachable,
    required this.policy,
    required this.enabled,
    required this.relay,
    required this.busy,
    required this.otherRoute,
    required this.failing,
    required this.gatewayRank,
    this.heardAgo,
  });

  final int reachable;
  final int policy;
  final int enabled;
  final int relay;

  /// Account pacing and per-path cooldowns affect priority only.
  final int busy;

  /// At least one eligible non-carrier first hop is present.
  final bool otherRoute;
  final bool failing;
  final int gatewayRank;
  final Duration? heardAgo;

  bool _canLead(int carriers) =>
      !failing && (otherRoute || carriers & ~busy != 0);

  int _packed(bool honorsBusy) {
    final micros = heardAgo?.inMicroseconds;
    // The reach window ends on an exact second. Rounding up puts even
    // a one-microsecond overrun on the other side of that boundary.
    final seconds = micros == null || micros < 0
        ? 1023
        : micros == 0
        ? 0
        : (1 + (micros - 1) ~/ Duration.microsecondsPerSecond).clamp(0, 1022);
    // Older v1 planners let a fresh reach report promote an otherwise
    // busy account. Their failing flag only removes priority, leaving
    // all authorized routes available for the usual fallback.
    final yieldPriority = honorsBusy
        ? failing
        : !_canLead(reachable & policy & enabled);
    return reachable |
        (policy << 3) |
        (enabled << 6) |
        (relay << 9) |
        (busy << 12) |
        (otherRoute ? 1 << 15 : 0) |
        (yieldPriority ? 1 << 16 : 0) |
        (gatewayRank << 17) |
        (seconds << 21);
  }
}

/// One synchronous decision across all private holders. The result can
/// narrow the offered route set but can never confer a live permission.
final class HolderPlan {
  const HolderPlan._(this._bits, this.length);
  static const capacity = 16;
  static const xmpp = 1;
  static const matrix = 2;
  static const email = 4;
  static const _all = xmpp | matrix | email;

  final int _bits;
  final int length;

  int? get first => _bits >> 48 == 0 ? null : (_bits >> 48) - 1;

  int carriers(int index) {
    RangeError.checkValidIndex(index, this, 'index', length);
    return (_bits >> (index * 3)) & _all;
  }

  static final _native = _load();
  static bool get isNative => _native != null;
  static bool get isBusyNative => _native?.honorsBusy ?? false;

  static _Planner? _load() {
    const symbol = 'conest_holder_plan_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_Native, _Batch>(
        symbol,
        isLeaf: true,
      );
      if (call(863, 0, 0, 0, 0, 0, 0, 0) != ((1 << 48) | 1)) {
        throw StateError('Holder planner ABI mismatch.');
      }
      // One fresh candidate with all carriers authorized and busy.
      final busy = call(0x7fff, 0, 0, 0, 0, 0, 0, 0);
      if (busy != _all && busy != ((1 << 48) | _all)) {
        throw StateError('Holder planner capacity ABI mismatch.');
      }
      return (batch: call, honorsBusy: busy == _all);
    }
    return null;
  }

  static HolderPlan select(List<HolderCandidate> rows) =>
      _select(rows, rows.isEmpty ? null : _native);

  /// Allows parity checks with builds that predate the optional symbol.
  static HolderPlan compatibilityForTesting(List<HolderCandidate> rows) =>
      _select(rows, null);

  static HolderPlan _select(List<HolderCandidate> rows, _Planner? native) {
    final n = rows.length;
    if (n > capacity) throw RangeError.range(n, 0, capacity);
    for (final row in rows) {
      final masks =
          row.reachable | row.policy | row.enabled | row.relay | row.busy;
      if (masks & ~_all != 0 ||
          row.relay & ~row.enabled != 0 ||
          row.gatewayRank < 0 ||
          row.gatewayRank >= capacity) {
        throw ArgumentError('Invalid private holder candidate.');
      }
    }
    if (native == null) return _compat(rows);
    int pair(int first) {
      if (first >= n) return 0;
      final low = rows[first]._packed(native.honorsBusy);
      return first + 1 == n
          ? low
          : low | (rows[first + 1]._packed(native.honorsBusy) << 32);
    }

    final bits = native.batch(
      pair(0),
      pair(2),
      pair(4),
      pair(6),
      pair(8),
      pair(10),
      pair(12),
      pair(14),
    );
    final selected = HolderPlan._(bits, n);
    final first = selected.first;
    if (bits < 0 ||
        (bits & ((1 << 48) - 1)) >> (3 * n) != 0 ||
        (first != null && first >= n)) {
      throw StateError('Invalid holder plan.');
    }
    for (var i = 0; i < n; i++) {
      final row = rows[i];
      final offered = selected.carriers(i);
      if (offered & ~(row.policy & row.reachable & row.enabled) != 0 ||
          (i == first && !row._canLead(offered))) {
        throw StateError('Holder plan expanded a route.');
      }
    }
    return selected;
  }

  static HolderPlan _compat(List<HolderCandidate> rows) {
    var bits = 0;
    var best = capacity + 1;
    var winner = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final allowed = row.reachable & row.policy & row.enabled;
      bits |= allowed << (3 * i);
      if (!row._canLead(allowed)) continue;
      final elapsed = row.heardAgo;
      final priority = allowed & row.relay & ~row.busy != 0
          ? 0
          : elapsed != null &&
                !elapsed.isNegative &&
                elapsed <= RouteScore.reachWindow
          ? 1 + row.gatewayRank
          : null;
      if (priority != null && priority < best) {
        winner = i + 1;
        best = priority;
      }
    }
    return HolderPlan._(bits | (winner << 48), rows.length);
  }
}

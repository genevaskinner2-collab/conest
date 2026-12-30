import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _PlanNative = Int64 Function(Uint64, Double, Double, Double, Double);
typedef _Plan = int Function(int, double, double, double, double);
typedef _HedgeNative =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Double, Int64);
typedef _Hedge = int Function(int, int, int, int, int, double, int);
typedef _RouteNative = Int64 Function(Int64, Double, Int64, Double, Int64);
typedef _Route = int Function(int, double, int, double, int);
typedef _RelayNative = Int64 Function(Int64, Int64);
typedef _Relay = int Function(int, int);
typedef _FeedbackNative = Int64 Function(Int64, Int64, Int64);
typedef _Feedback = int Function(int, int, int);

extension type const BlockFeedback._(int code) {
  bool get rest => code == -1;
  bool get probeFailed => code == -2;
  Duration? get late => code > 0 ? Duration(milliseconds: code) : null;
}

typedef _Planner = ({
  _Plan refill,
  _Plan? limited,
  _Plan? choice,
  _Hedge? hedge,
  _Route? route,
  _Route? timedRoute,
  _Relay? relay,
  _Relay? backup,
  _Feedback? feedback,
});

/// Receive-window and send-route decisions. No native state, transfer
/// identities, authorization data or block contents.
abstract final class BlockSchedule {
  static const _enabled = bool.fromEnvironment(
    'CONEST_BLOCK_SCHEDULE',
    defaultValue: true,
  );
  static final _native = _enabled ? _load() : null;
  static bool get isNative => _native != null;
  static bool get hasNativeLimits => _native?.limited != null;
  static bool get hasNativeChoice => _native?.choice != null;
  static bool get hasNativeHedge => _native?.hedge != null;
  static bool get hasNativeRoute =>
      hasNativeTimedRoute || _native?.route != null;
  static bool get hasNativeTimedRoute => _native?.timedRoute != null;
  static bool get hasNativeRelay => _native?.relay != null;
  static bool get hasNativeBackup => _native?.backup != null;
  static bool get hasNativeFeedback => _native?.feedback != null;

  static _Planner? _load() {
    const symbol = 'conest_block_schedule_v1';
    const limitedName = 'conest_block_schedule_v2';
    const choiceName = 'conest_block_choice_v1';
    const hedgeName = 'conest_block_hedge_v1';
    const routeName = 'conest_block_route_v1';
    const timedRouteName = 'conest_block_route_v2';
    const relayName = 'conest_block_relay_v1';
    const backupName = 'conest_block_backup_v1';
    const feedbackName = 'conest_block_feedback_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_PlanNative, _Plan>(
        symbol,
        isLeaf: true,
      );
      const header = (2 << 32) | (2 << 36) | (1 << 40);
      if (call(header | 0x8080, 1, 1, 0, 0) != 1 ||
          call(header, 1, 1, 0, 0) != (1 | 2 << 3 | 1 << 6 | 2 << 9) ||
          call(0, 1, 1, 0, 0) != -1) {
        throw StateError('Attachment scheduler ABI mismatch.');
      }
      final limited = library.providesSymbol(limitedName)
          ? library.lookupFunction<_PlanNative, _Plan>(
              limitedName,
              isLeaf: true,
            )
          : null;
      if (limited != null &&
          (limited(header | 3 << 48 | 1 << 52, 1, 1, 0, 0) != (1 | 1 << 3) ||
              limited(header | 0x8000 | 1 << 44 | 2 << 55, 1, 1, 0, 0) != 0 ||
              limited(header | 1 << 55, 1, 1, 0, 0) != -1)) {
        throw StateError('Attachment window limits ABI mismatch.');
      }
      final choice = library.providesSymbol(choiceName)
          ? library.lookupFunction<_PlanNative, _Plan>(choiceName, isLeaf: true)
          : null;
      final hedge = library.providesSymbol(hedgeName)
          ? library.lookupFunction<_HedgeNative, _Hedge>(
              hedgeName,
              isLeaf: true,
            )
          : null;
      if (choice != null &&
          (choice(header | 1 << 44, 1, 1, 0, 0) != 2 ||
              choice(header | 0x8081 | 1 << 44, 1, 1, 0, 0) != 0 ||
              choice(header | 4 << 44, 1, 1, 0, 0) != -1)) {
        throw StateError('Attachment source choice ABI mismatch.');
      }
      if (hedge != null &&
          (hedge(90, 0, 10, 0, 2, 0.1, 0) != 1 ||
              hedge(89, 0, 10, 0, 2, 0.1, 0) != 0 ||
              hedge(0, 0, 10, 1, 2, 0.1, 1) != 1 ||
              hedge(90, 0, 10, 2, 2, 0.1, 1) != 0)) {
        throw StateError('Attachment hedge ABI mismatch.');
      }
      final route = library.providesSymbol(routeName)
          ? library.lookupFunction<_RouteNative, _Route>(
              routeName,
              isLeaf: true,
            )
          : null;
      if (route != null &&
          (route(1, 1, 0, 3, 0) != 0 ||
              route(1, 1, 1, 3, 0) != 1 ||
              route(2, 1, 0, 0.1, 0) != 1 ||
              route(16, 1, 0, 1, 0) != -1)) {
        throw StateError('Attachment route order ABI mismatch.');
      }
      final timedRoute = library.providesSymbol(timedRouteName)
          ? library.lookupFunction<_RouteNative, _Route>(
              timedRouteName,
              isLeaf: true,
            )
          : null;
      if (timedRoute != null &&
          (timedRoute(16, 8, 0, 1, 0) != 1 ||
              timedRoute(32, 1, 0, 8, 0) != 0 ||
              timedRoute(24, 1, 0, 8, 0) != 0 ||
              timedRoute(64, 1, 0, 8, 0) != -1)) {
        throw StateError('Attachment route timing ABI mismatch.');
      }
      final relay = library.providesSymbol(relayName)
          ? library.lookupFunction<_RelayNative, _Relay>(
              relayName,
              isLeaf: true,
            )
          : null;
      if (relay != null &&
          (relay(1, -1) != 1 ||
              relay(9, -1) != 0 ||
              relay(5, 0) != 2 ||
              relay(16, 0) != -1)) {
        throw StateError('Attachment relay decision ABI mismatch.');
      }
      final backup = library.providesSymbol(backupName)
          ? library.lookupFunction<_RelayNative, _Relay>(
              backupName,
              isLeaf: true,
            )
          : null;
      if (backup != null &&
          (backup(1, 200) != 0 ||
              backup(3, 200) != 200 ||
              backup(5, 200) != 200 ||
              backup(13, 200) != -1 ||
              backup(13, 0) != 0)) {
        throw StateError('Attachment backup ABI mismatch.');
      }
      final feedback = library.providesSymbol(feedbackName)
          ? library.lookupFunction<_FeedbackNative, _Feedback>(
              feedbackName,
              isLeaf: true,
            )
          : null;
      if (feedback != null &&
          (feedback(1, 0, 3) != 120000 ||
              feedback(2, 3, 3) != 0 ||
              feedback(2, 0, 6) != 0 ||
              feedback(2, 0, 1) != -1 ||
              feedback(2, 0, 5) != -2 ||
              feedback(2, 0, 8) != -3)) {
        throw StateError('Attachment feedback ABI mismatch.');
      }
      return (
        refill: call,
        limited: limited,
        choice: choice,
        hedge: hedge,
        route: route,
        timedRoute: timedRoute,
        relay: relay,
        backup: backup,
        feedback: feedback,
      );
    }
    return null;
  }

  /// Older completions can finish their own request without replacing a
  /// later route proof. A failed probe cannot restart the cooldown.
  static BlockFeedback feedback({
    required int sequence,
    required int lastSuccess,
    required bool sameRound,
    required bool deadline,
    required bool cooling,
  }) {
    final native = _native?.feedback;
    if (native != null) {
      final code = native(
        sequence,
        lastSuccess,
        (sameRound ? 1 : 0) | (deadline ? 2 : 0) | (cooling ? 4 : 0),
      );
      if (code < -2 || code > 120000 || (deadline ? code < 0 : code > 0)) {
        throw StateError('Invalid attachment feedback.');
      }
      return BlockFeedback._(code);
    }
    if (!sameRound || sequence <= lastSuccess) return const BlockFeedback._(0);
    if (deadline) return BlockFeedback._(cooling ? 0 : 120000);
    return BlockFeedback._(cooling ? -2 : -1);
  }

  /// Null waits for the primary, zero starts a backup. A positive duration
  /// allows one more check unless a primary result arrives sooner.
  static Duration? backup({
    required int remainingUs,
    required bool permitted,
    required bool busy,
    required bool failedProbe,
    required bool rechecked,
  }) {
    final native = _native?.backup;
    if (native != null) {
      final delay = native(
        (permitted ? 1 : 0) |
            (busy ? 2 : 0) |
            (failedProbe ? 4 : 0) |
            (rechecked ? 8 : 0),
        remainingUs,
      );
      if (delay < 0) return null;
      if (delay == 0) return Duration.zero;
      if (rechecked || delay != remainingUs || delay > 300000000) {
        throw StateError('Invalid backup recheck');
      }
    } else {
      if (!permitted || remainingUs < 0 || remainingUs > 300000000) return null;
      if (remainingUs == 0 || !(busy || failedProbe)) return Duration.zero;
      if (rechecked) return null;
    }
    // Platform timers truncate milliseconds. A cooldown must not be
    // checked just before its deadline and lost to rounding.
    return Duration(milliseconds: (remainingUs + 999) ~/ 1000);
  }

  /// The calling contact and current route still have to permit relay use.
  static ({bool allow, bool probe}) relayPlan({
    required bool lanUsable,
    required bool resting,
    required bool late,
    required bool probeUsed,
    required int ageUs,
  }) {
    final flags =
        (lanUsable ? 1 : 0) |
        (resting ? 2 : 0) |
        (late ? 4 : 0) |
        (probeUsed ? 8 : 0);
    final result = _native?.relay?.call(flags, ageUs);
    const direct = (allow: false, probe: false);
    const fallback = (allow: true, probe: false);
    const probe = (allow: true, probe: true);
    if (result != null) {
      return switch (result) {
        0 => direct,
        1 when !probeUsed => probe,
        2 => fallback,
        _ => throw StateError('Invalid attachment relay decision.'),
      };
    }
    if (!lanUsable || resting || late) return fallback;
    if (probeUsed || (ageUs >= 0 && ageUs <= 180000000)) return direct;
    return probe;
  }

  /// Reverse the pair only when the second route wins. An unsupported
  /// measurement or absent ABI returns null for the compatible Dart sort.
  static bool? secondRouteFirst({
    required bool firstMeasured,
    required bool firstResting,
    required bool firstLate,
    required double firstRate,
    required int firstLoad,
    required bool secondMeasured,
    required bool secondResting,
    required bool secondLate,
    required double secondRate,
    required int secondLoad,
  }) {
    final timing = (firstLate ? 16 : 0) | (secondLate ? 32 : 0);
    final route = _native?.timedRoute ?? (timing == 0 ? _native?.route : null);
    final flags =
        (firstMeasured ? 1 : 0) |
        (firstResting ? 2 : 0) |
        (secondMeasured ? 4 : 0) |
        (secondResting ? 8 : 0) |
        timing;
    final result = route?.call(
      flags,
      firstRate,
      firstLoad,
      secondRate,
      secondLoad,
    );
    return switch (result) {
      0 => false,
      1 => true,
      -1 || null => null,
      _ => throw StateError('Invalid attachment route order'),
    };
  }

  /// One byte per current source (load and flags), then count, capacity
  /// and aggregate provider limit. The rates follow the same source order.
  /// Never submit a restricted window to the older unrestricted planner.
  static int refill(
    int rows,
    int count,
    int capacity,
    int providerLimit,
    double a,
    double b,
    double c,
    double d, {
    int held = 0,
    int linked = 0,
    int maxPaths = 0,
    int retained = 0,
    int readsPerAccount = 0,
  }) {
    final native = _native;
    if (native == null) return -1;
    final flags = rows | count << 32 | capacity << 36 | providerLimit << 40;
    if (held != 0 || linked != 0 || retained != 0) {
      final limits =
          held << 44 |
          linked << 48 |
          maxPaths << 52 |
          retained << 55 |
          readsPerAccount << 59;
      return native.limited?.call(flags | limits, a, b, c, d) ?? -1;
    }
    return native.refill(flags, a, b, c, d);
  }

  /// As for refill, but a live exclusion mask applies to just this index.
  static int choice(
    int rows,
    int count,
    int capacity,
    int providerLimit,
    int excluded,
    double a,
    double b,
    double c,
    double d,
  ) {
    final flags =
        rows |
        count << 32 |
        capacity << 36 |
        providerLimit << 40 |
        excluded << 44;
    return _native?.choice?.call(flags, a, b, c, d) ?? -1;
  }

  static bool mayHedge(
    int sent,
    int hedged,
    int bytes,
    int inFlight,
    int limit,
    double share,
    bool probing,
  ) {
    final native = _native?.hedge;
    if (native != null) {
      return native(
            sent,
            hedged,
            bytes,
            inFlight,
            limit,
            share,
            probing ? 1 : 0,
          ) ==
          1;
    }
    return bytes > 0 &&
        sent >= 0 &&
        hedged >= 0 &&
        inFlight >= 0 &&
        inFlight < limit &&
        share >= 0 &&
        share <= 1 &&
        (probing || hedged + bytes <= (sent + bytes) * share);
  }
}

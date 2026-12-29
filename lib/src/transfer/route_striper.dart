import 'dart:async';

import '../path_stats.dart';
import 'block_schedule.dart';
import 'route_lifecycle.dart';

/// Shares a file's blocks between the routes to one peer (LAN, Iroh…) in
/// proportion to what each delivers: each block goes to the route whose
/// measured speed, shared with the blocks already on it, is best. A route
/// that fails rests for a while; a block that is late is sent again on
/// another route, within a small budget (hedging).
///
/// Pure bookkeeping with an injectable clock; the caller sends.
class RouteStriper<R> {
  RouteStriper({
    DateTime Function()? now,
    Map<R, double> priorBytesPerSecond = const {},
    this.maxHedgeShare = 0.10,
    this.maxHedgesInFlight = 2,
  }) : _now = now ?? DateTime.now,
       _prior = priorBytesPerSecond;

  final DateTime Function() _now;
  final Map<R, double> _prior;

  /// Extra bytes hedging may add, as a share of the bytes sent.
  final double maxHedgeShare;
  final int maxHedgesInFlight;

  static const _defaultPrior = 1024.0 * 1024; // 1 MB/s until measured.
  static const _minHedgeDelay = Duration(seconds: 3);

  final Map<R, _RouteState> _routes = {};
  final Set<Timer> _deadlines = {};
  final Set<Completer<bool>> _pending = {};
  Object _turn = Object();
  int _sentBytes = 0;
  int _hedgedBytes = 0;
  int _hedgesInFlight = 0;

  /// A new interface cannot inherit LAN proof, a failed probe, or a stale
  /// completion. The file's cumulative byte budget still applies.
  /// On network loss the caller also invalidates the logical request,
  /// allowing its slot to reopen while the transport drains. Cache eviction
  /// alone must still wait for the outcome of an accepted handoff.
  void resetRoutes({bool retirePending = false}) {
    _turn = Object();
    for (final deadline in _deadlines) {
      deadline.cancel();
    }
    _deadlines.clear();
    _routes.clear();
    _hedgesInFlight = 0;
    if (retirePending) {
      for (final request in _pending) {
        request.complete(false);
      }
      _pending.clear();
    }
  }

  _RouteState _state(R route) => _routes.putIfAbsent(
    route,
    () => _RouteState(
      PathStats(priorBytesPerSecond: _prior[route] ?? _defaultPrior),
    ),
  );

  /// The numbers kept for [route]: the same [PathStats] the transport
  /// registry and the route health tracker use for their paths.
  PathStats statsOf(R route) => _state(route).stats;

  /// Measured speed of [route] (bytes a second, smoothed).
  double speedOf(R route) => _state(route).bytesPerSecond;

  /// Outstanding leases, including speculative copies. A cancelled lease
  /// frees its slot without being treated as a delivery or a failure.
  int inFlightOn(R route) => _routes[route]?.inFlight ?? 0;

  /// Forget only a retired route's measurements. A live lease must still
  /// settle against its original state and the file keeps its byte budget.
  void forgetIdle(R route) {
    if (inFlightOn(route) == 0) _routes.remove(route);
  }

  /// [available] routes, best first for the next block: resting routes
  /// last, timely before late, then by speed shared with blocks in flight.
  List<R> order(Iterable<R> available) {
    // The usual case is a short LAN/Iroh list. Do not allocate a hash
    // table for each range or mutate the caller's candidate order.
    final List<R> routes;
    if (available is List<R> && available.length <= 2) {
      if (available.length < 2) return List.of(available);
      final a = available.first;
      final b = available.last;
      if (a == b) return [a];
      routes = [a, b];
    } else {
      routes = available.toSet().toList();
      if (routes.length < 2) return routes;
    }
    final now = _now();
    // Outbound binary blocks race at most LAN and Iroh. Keep both
    // eligible for fallback, even when a route is cooling down.
    if (routes.length == 2 && BlockSchedule.hasNativeRoute) {
      final a = _state(routes[0]);
      final b = _state(routes[1]);
      final reverse = BlockSchedule.secondRouteFirst(
        firstMeasured: a.samples > 0,
        firstResting: a.restingUntil?.isAfter(now) == true,
        firstLate: a.lateUntil?.isAfter(now) == true,
        firstRate: a.bytesPerSecond,
        firstLoad: a.inFlight,
        secondMeasured: b.samples > 0,
        secondResting: b.restingUntil?.isAfter(now) == true,
        secondLate: b.lateUntil?.isAfter(now) == true,
        secondRate: b.bytesPerSecond,
        secondLoad: b.inFlight,
      );
      if (reverse != null) {
        if (reverse) {
          final first = routes[0];
          routes[0] = routes[1];
          routes[1] = first;
        }
        return routes;
      }
    }
    double score(R route) {
      final state = _state(route);
      return state.bytesPerSecond / (state.inFlight + 1);
    }

    bool resting(R route) => _state(route).restingUntil?.isAfter(now) == true;
    bool delayed(R route) =>
        !resting(route) && _state(route).lateUntil?.isAfter(now) == true;
    // A route known to work, and not resting.
    final working = routes
        .where((r) => _state(r).samples > 0 && !resting(r))
        .toList();
    // A route not measured yet gets one block, so its speed is learned
    // rather than guessed: when nothing is known to work, or when every
    // route known to work is busy. Never ahead of an idle working route,
    // and a route that failed rests longer each time (see [failed]).
    final workingAllBusy = working.every((r) => _state(r).inFlight > 0);
    bool probe(R route) =>
        _state(route).samples == 0 &&
        _state(route).inFlight == 0 &&
        !resting(route) &&
        (working.isEmpty || workingAllBusy);
    routes.sort((a, b) {
      final rest = (resting(a) ? 1 : 0).compareTo(resting(b) ? 1 : 0);
      if (rest != 0) return rest;
      final delay = (delayed(a) ? 1 : 0).compareTo(delayed(b) ? 1 : 0);
      if (delay != 0) return delay;
      final first = (probe(a) ? 0 : 1).compareTo(probe(b) ? 0 : 1);
      if (first != 0) return first;
      // Whatever its guessed speed, a route not measured never goes ahead
      // of an idle route that has delivered.
      bool idleMeasured(R r) =>
          _state(r).samples > 0 && _state(r).inFlight == 0;
      final idle = (idleMeasured(a) ? 0 : 1).compareTo(idleMeasured(b) ? 0 : 1);
      if (idle != 0 && (_state(a).samples == 0 || _state(b).samples == 0)) {
        return idle;
      }
      return score(b).compareTo(score(a));
    });
    return routes;
  }

  /// A block on [route] was late, so it is not to be counted on for a
  /// while (it may have lost its path).
  void noteLate(R route, {StripeLease<R>? lease}) {
    if (lease != null &&
        (lease._ended ||
            !identical(lease._turn, _turn) ||
            lease.route != route)) {
      return;
    }
    final state = _state(route);
    final now = _now();
    final duration = BlockSchedule.feedback(
      sequence: lease?._sequence ?? state.sequence + 1,
      lastSuccess: state.lastSuccess,
      sameRound: lease == null || lease._failureRound == state.failureRound,
      deadline: true,
      cooling: state.stats.coolingAt(now),
    ).late;
    if (duration != null) state.lateUntil = now.add(duration);
  }

  bool isLate(R route) => _state(route).lateUntil?.isAfter(_now()) == true;

  /// Read the route once: proof of recent delivery, lateness and
  /// cooldown must refer to the same instant even at a clock boundary.
  ({bool allow, bool probe}) relayPlan(
    R lan, {
    required bool lanUsable,
    required bool probeUsed,
  }) {
    final now = _now();
    final route = _routes[lan];
    final last = route?.lastSuccessAt;
    return BlockSchedule.relayPlan(
      lanUsable: lanUsable,
      resting: route?.restingUntil?.isAfter(now) == true,
      late: route?.lateUntil?.isAfter(now) == true,
      probeUsed: probeUsed,
      ageUs: last == null || last.isAfter(now)
          ? -1
          : now.difference(last).inMicroseconds,
    );
  }

  /// Whether [route] delivered a block in the last [within].
  bool deliveredWithin(R route, Duration within) {
    final at = _state(route).lastSuccessAt;
    if (at == null) return false;
    final age = _now().difference(at);
    return !age.isNegative && age <= within;
  }

  /// Earliest instant at which route preference can change without a new
  /// request, response or interface event.
  Duration? nextChangeIn(R route, DateTime now) {
    final state = _routes[route];
    final late = state?.lateUntil;
    final rest = state?.restingUntil;
    final lateIn = late != null && late.isAfter(now)
        ? late.difference(now)
        : null;
    if (rest == null || !rest.isAfter(now)) return lateIn;
    final restIn = rest.difference(now);
    return lateIn == null || restIn < lateIn ? restIn : lateIn;
  }

  /// Whether [route] failed lately and is resting.
  bool isResting(R route) =>
      _state(route).restingUntil?.isAfter(_now()) == true;

  /// A peer may take one early request during cooldown. Once that probe
  /// fails, unrelated provider arrivals cannot spend it again.
  bool probeFailed(R route) {
    final state = _routes[route];
    final deadline = state?.failedProbeUntil;
    return deadline != null &&
        identical(state?.restingUntil, deadline) &&
        deadline.isAfter(_now());
  }

  /// Whether [route] has not delivered a block yet (its speed is a guess).
  bool unmeasured(R route) => _state(route).samples == 0;

  /// A block of [bytes] starts on [route].
  StripeLease<R> begin(
    R route,
    int bytes, {
    bool hedge = false,
    bool probing = false,
  }) {
    final state = _state(route);
    state.inFlight++;
    if (hedge) {
      _hedgesInFlight++;
      if (!probing) _hedgedBytes += bytes;
    }
    return StripeLease._(
      route,
      bytes,
      _now(),
      hedge,
      _turn,
      state.failureRound,
      ++state.sequence,
    );
  }

  /// The block arrived: its time feeds [route]'s speed.
  void succeeded(StripeLease<R> lease) {
    if (!_end(lease)) return;
    final state = _state(lease.route);
    if (lease._sequence > state.lastSuccess) {
      state.lastSuccess = lease._sequence;
    }
    final now = _now();
    final elapsed = now.difference(lease.startedAt);
    if (elapsed > Duration.zero && lease.bytes > 0) {
      state.stats.recordSuccess(now, bytes: lease.bytes, took: elapsed);
      state.addSample(elapsed.inMicroseconds);
    } else {
      state.stats.recordSuccess(now);
    }
    state.lateUntil = null;
    _sentBytes += lease.bytes;
  }

  /// The block did not go on [route]: it rests, for 5 s the first time and
  /// twice as long for each failure in a row (to 5 minutes).
  void failed(StripeLease<R> lease) {
    if (!_end(lease)) return;
    final state = _state(lease.route);
    // Blocks that were already in flight when it began resting do not
    // make it rest longer.
    // A newer block may already have succeeded on this route while an
    // older timed-out send was draining. Keep the more recent proof.
    final now = _now();
    final plan = BlockSchedule.feedback(
      sequence: lease._sequence,
      lastSuccess: state.lastSuccess,
      sameRound: lease._failureRound == state.failureRound,
      deadline: false,
      cooling: state.stats.coolingAt(now),
    );
    if (plan.probeFailed) {
      state.failedProbeUntil = state.restingUntil;
    }
    if (!plan.rest) return;
    state.failureRound++;
    state.stats.recordFailure(
      now,
      cooldown: RouteLifecycle.routeCooldown(state.stats.failureStreak),
    );
  }

  /// The block was not needed after all (it came another way, or the
  /// transfer ended): [lease]'s route is neither credited nor blamed.
  void cancelled(StripeLease<R> lease) {
    _end(lease);
  }

  /// [route] was heard from outside any block of its own (a block that
  /// arrived after its ask was forgotten): it no longer rests.
  void heardFrom(R route) {
    final state = _state(route);
    state.lateUntil = null;
    state.lastSuccess = ++state.sequence;
    // Ends the rest and the failure streak, with no speed sample.
    state.stats.recordSuccess(_now());
  }

  bool _end(StripeLease<R> lease) {
    if (lease._ended || !identical(lease._turn, _turn)) return false;
    lease._ended = true;
    final state = _state(lease.route);
    if (state.inFlight > 0) state.inFlight--;
    if (lease.hedge && _hedgesInFlight > 0) _hedgesInFlight--;
    return true;
  }

  /// How long a block on [route] may take before another route may send
  /// it too: twice the slow end (90th percentile) of its recent blocks, at
  /// least 3 s.
  Duration hedgeDelay(R route) {
    final state = _state(route);
    final cached = state.cachedDelay;
    if (cached != null) return cached;
    final length = state.blockUs.length;
    final rank = ((length - 1) * 9 + 5) ~/ 10;
    // On ordinary fast routes P90 cannot exceed the three-second floor.
    // Avoid copying and sorting a sample table after every delivered block.
    if (length == 0 || state.slowSamples < length - rank) {
      return state.cachedDelay = _minHedgeDelay;
    }
    final times = List<int>.of(state.blockUs)..sort();
    return state.cachedDelay = Duration(microseconds: times[rank] * 2);
  }

  /// Whether a block of [bytes] may be sent once more on another route. A
  /// block on a route not measured yet ([probing]) may always be, within the
  /// number in flight: it would otherwise wait out a route that may be dead.
  bool mayHedge(int bytes, {bool probing = false}) => BlockSchedule.mayHedge(
    _sentBytes,
    _hedgedBytes,
    bytes,
    _hedgesInFlight,
    maxHedgesInFlight,
    maxHedgeShare,
    probing,
  );

  /// A completed primary owns no outstanding timer. A change of interface
  /// cancels every pending deadline, leaving the already-started handoff
  /// free to finish without mutating measurements on the new interface.
  Future<bool?> _waitForPrimary(Future<bool> primary, Duration delay) {
    final outcome = Completer<bool?>();
    late final Timer timer;
    timer = Timer(delay, () {
      if (_deadlines.remove(timer)) outcome.complete(null);
    });
    _deadlines.add(timer);
    primary.then((ok) {
      if (outcome.isCompleted) return;
      if (_deadlines.remove(timer)) timer.cancel();
      outcome.complete(ok);
    });
    return outcome.future;
  }

  /// One primary, then the next route on failure. When allowed, start a
  /// second handoff after a slow primary and count only the first winner.
  Future<bool> sendBlock(
    Iterable<R> available, {
    required int bytes,
    required Future<bool> Function(R route) send,
    required bool Function() stillActive,
    required bool Function() hedgesAllowed,
    required bool Function(Object error) isCancellation,
  }) {
    final request = Completer<bool>();
    _pending.add(request);
    // Deliberately register before send() can synchronously reset routes.
    // Remove completed requests immediately. A shared never-ending reset
    // future would retain one listener for every block on a stable link.
    _dispatchBlock(
      available,
      bytes: bytes,
      send: send,
      stillActive: stillActive,
      hedgesAllowed: hedgesAllowed,
      isCancellation: isCancellation,
    ).then(
      (ok) {
        if (_pending.remove(request)) request.complete(ok);
      },
      onError: (Object error, StackTrace stack) {
        if (_pending.remove(request)) request.completeError(error, stack);
      },
    );
    return request.future;
  }

  Future<bool> _dispatchBlock(
    Iterable<R> available, {
    required int bytes,
    required Future<bool> Function(R route) send,
    required bool Function() stillActive,
    required bool Function() hedgesAllowed,
    required bool Function(Object error) isCancellation,
  }) async {
    final turn = _turn;
    bool current() => identical(turn, _turn) && stillActive();
    Future<bool> attempt(StripeLease<R> lease) async {
      try {
        final ok = await send(lease.route);
        if (!current()) {
          cancelled(lease);
        } else if (ok) {
          succeeded(lease);
        } else {
          failed(lease);
        }
        return ok;
      } catch (error) {
        if (isCancellation(error) || !current()) {
          cancelled(lease);
        } else {
          failed(lease);
        }
        return false;
      }
    }

    final routes = order(available);
    for (var i = 0; i < routes.length; i++) {
      if (!current()) return false;
      final route = routes[i];
      final probing = unmeasured(route);
      final lease = begin(route, bytes);
      final primary = attempt(lease);
      if (i + 1 == routes.length || !current()) return primary;
      final outcome = await _waitForPrimary(primary, hedgeDelay(route));
      if (outcome == true) return true;
      if (outcome == false) continue;
      if (!current()) return primary;
      // Even if hedging is disabled, a late LAN may release relay fallback.
      noteLate(route, lease: lease);
      final backup = routes[i + 1];
      var probe = probing || unmeasured(backup);
      Duration? plan({required bool rechecked}) {
        final state = _state(backup);
        final until = state.restingUntil;
        final wait = until?.difference(_now()).inMicroseconds ?? 0;
        return BlockSchedule.backup(
          remainingUs: wait > 0 ? wait : 0,
          permitted: hedgesAllowed() && mayHedge(bytes, probing: probe),
          busy: state.inFlight > 0,
          failedProbe:
              until != null && identical(until, state.failedProbeUntil),
          rechecked: rechecked,
        );
      }

      var delay = plan(rechecked: false);
      if (!current()) return primary;
      if (delay != null && delay > Duration.zero) {
        final result = await _waitForPrimary(primary, delay);
        if (result == true) return true;
        if (result == false) continue;
        if (!current()) return primary;
        probe = probing || unmeasured(backup);
        delay = plan(rechecked: true);
        if (!current()) return primary;
      }
      if (delay == null) {
        if (await primary) return true;
        continue;
      }
      final hedge = attempt(begin(backup, bytes, hedge: true, probing: probe));
      final winner = Completer<bool>();
      var left = 2;
      void finished(bool ok) {
        left--;
        if (!winner.isCompleted && (ok || left == 0)) winner.complete(ok);
      }

      primary.then(finished);
      hedge.then(finished);
      if (await winner.future) return true;
      i++;
    }
    return false;
  }
}

class StripeLease<R> {
  StripeLease._(
    this.route,
    this.bytes,
    this.startedAt,
    this.hedge,
    this._turn,
    this._failureRound,
    this._sequence,
  );
  final R route;
  final int bytes;
  final DateTime startedAt;
  final bool hedge;
  final Object _turn;
  final int _failureRound;
  final int _sequence;
  bool _ended = false;
}

class _RouteState {
  _RouteState(this.stats);
  final PathStats stats;
  double get bytesPerSecond => stats.bytesPerSecond ?? 0;
  int get samples => stats.throughputSamples;
  DateTime? get lastSuccessAt => stats.lastSuccessAt;
  DateTime? get restingUntil => stats.cooldownUntil;
  int inFlight = 0;
  int failureRound = 0;
  DateTime? failedProbeUntil;
  int sequence = 0;
  int lastSuccess = 0;
  DateTime? lateUntil;
  final List<int> blockUs = [];
  int _nextSample = 0;
  int slowSamples = 0;
  Duration? cachedDelay;

  void addSample(int elapsedUs) {
    final floor = RouteStriper._minHedgeDelay.inMicroseconds ~/ 2;
    if (blockUs.length < 32) {
      blockUs.add(elapsedUs);
    } else {
      if (blockUs[_nextSample] > floor) slowSamples--;
      blockUs[_nextSample] = elapsedUs;
      _nextSample = (_nextSample + 1) & 31;
    }
    if (elapsedUs > floor) slowSamples++;
    cachedDelay = null;
  }
}

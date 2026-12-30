/// One limiter per network account (and per relay), shared by every chat,
/// group and own device that sends through it, so no account is banned for
/// sending too much or too fast.
///
/// What it does:
/// - Paces sends with a token bucket ([LimiterBudget.gap] between tokens,
///   [LimiterBudget.burst] at most at once) and an optional quota per
///   window (messages an hour, bytes a minute).
/// - Queues a burst, oldest first, in a bounded queue; a send whose turn
///   would come after its deadline is refused at once, so the caller tries
///   another route instead of waiting behind this one.
/// - Obeys a server's "slow down" exactly: the account rests as long as the
///   server said ([NetworkLimiter.pushedBack]); without a named wait the gap
///   doubles and eases after each send that goes through.
/// - Tells the dispatcher when it is [NetworkLimiter.nearLimit], so another
///   route goes first.
///
/// It runs on one timer, armed only while something waits: no polling.
library;

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../own_mesh/mesh_owner.dart' show MeshOwner;

/// Which sends go first when the queue is full: [interactive] sends (a
/// message someone is waiting for) displace [bulk] ones (file blocks, copies,
/// sync), never the other way round.
enum LimiterPriority { interactive, bulk }

enum LimiterRefusal {
  /// The turn would come after the send's deadline.
  wouldWait,

  /// The queue is full of sends that rank at least as high.
  queueFull,

  /// A higher-priority send took the place in the queue.
  shed,

  /// The deadline passed while waiting.
  expired,

  /// The limiter was closed.
  closed,
}

/// A send was not let through. The caller tries another route, or later.
class LimiterRefused implements Exception {
  const LimiterRefused(this.reason, {this.retryIn, this.sendAttempted = false});

  final LimiterRefusal reason;

  /// False only when every contributing path proves local admission failed
  /// before any send. Server slow-downs and uncertain outcomes set this true.
  final bool sendAttempted;

  /// When a send would have its turn, if known.
  final Duration? retryIn;

  @override
  String toString() =>
      'Rate limit: ${reason.name}'
      '${retryIn == null ? '' : ' (turn in ${retryIn!.inSeconds} s)'}';
}

/// An error that says a server asked to slow down (HTTP 429, Telegram
/// FLOOD_WAIT, Matrix `M_LIMIT_EXCEEDED`, an email "450 too much mail").
abstract interface class ServerSlowDown {
  /// Null when this error is not a slow-down; the wait the server named, or
  /// [Duration.zero] when it asked to slow down without naming one.
  Duration? get slowDownFor;
}

/// The slow-down in [error], if it is one.
Duration? serverSlowDownOf(Object error) =>
    error is ServerSlowDown ? error.slowDownFor : null;

/// What a network allows one account; see [NetworkBudgets] for the values
/// and where they come from.
class LimiterBudget {
  const LimiterBudget({
    required this.name,
    this.gap = Duration.zero,
    this.burst = 1,
    this.maxGap = const Duration(seconds: 30),
    this.quota,
    this.window = const Duration(minutes: 1),
    this.maxQueue = 32,
    this.maxWait = const Duration(seconds: 30),
    this.comfortWait = const Duration(seconds: 2),
    this.maxRest = const Duration(hours: 24),
    this.costInBytes = false,
  });

  final String name;

  /// Time for one more send to be allowed (zero: no pacing).
  final Duration gap;

  /// Sends allowed back to back after a quiet time.
  final int burst;

  /// The most the gap grows to when a server pushes back without a wait.
  final Duration maxGap;

  /// Units (sends, or bytes when sends have a cost) per [window]; null for
  /// no quota.
  final int? quota;
  final Duration window;

  /// Sends waiting for their turn, at most.
  final int maxQueue;

  /// How long a send waits for its turn unless it says otherwise.
  final Duration maxWait;

  /// A route that would make a send wait longer than this is "near its
  /// limit": the dispatcher prefers another.
  final Duration comfortWait;

  /// The longest rest a server's "slow down" is obeyed for.
  final Duration maxRest;

  /// The quota counts bytes (radio airtime), not sends: each frame costs
  /// its length.
  final bool costInBytes;

  /// The same budget without a quota (tests and carriers whose quota is
  /// not wanted).
  LimiterBudget withoutQuota() => LimiterBudget(
    name: name,
    gap: gap,
    burst: burst,
    maxGap: maxGap,
    window: window,
    maxQueue: maxQueue,
    maxWait: maxWait,
    comfortWait: comfortWait,
    maxRest: maxRest,
    costInBytes: costInBytes,
  );

  LimiterBudget copyWith({Duration? gap, int? burst, int? quota}) =>
      LimiterBudget(
        name: name,
        gap: gap ?? this.gap,
        burst: burst ?? this.burst,
        maxGap: maxGap,
        quota: quota ?? this.quota,
        window: window,
        maxQueue: maxQueue,
        maxWait: maxWait,
        comfortWait: comfortWait,
        maxRest: maxRest,
        costInBytes: costInBytes,
      );
}

/// Something that sends through a [NetworkLimiter] (the dispatcher asks
/// whether it is near its limit before choosing a route).
abstract interface class RateLimited {
  NetworkLimiter? get limiter;
}

/// Tells the dispatcher whether one send is waiting for its turn behind a
/// limiter. The dispatcher runs the send in a zone that carries the probe;
/// [NetworkLimiter.acquire] raises [waiting] while the send is queued and
/// lowers it when its turn comes (or it is refused).
class LimiterWaitProbe {
  /// Only currently queued probes are registered. A probe can await more
  /// than one frame, potentially on several limiters at the same time.
  LimiterWaitProbe({Set<LimiterWaitProbe>? ownerWaits})
    : _ownerWaits = ownerWaits;

  final Set<LimiterWaitProbe>? _ownerWaits;
  static const Object zoneKey = #conestLimiterWaitProbe;
  int waiting = 0;
  final List<bool Function()> _conditions = [];
  DateTime? _heldUntil;
  DateTime Function() _heldClock = monotonicNow;

  bool _abandoned = false;
  Map<NetworkLimiter, int>? _queues;

  /// Cancel this operation's queued turns at once. A retried envelope,
  /// another chat and a turn already granted keep their original budgets.
  bool get abandoned => _abandoned;
  set abandoned(bool value) {
    if (_abandoned == value) return;
    _abandoned = value;
    final queues = _queues;
    if (!value || queues == null) return;
    final error = queueCancellation;
    if (error == null) return;
    for (final limiter in queues.keys.toList()) {
      limiter._cancelQueued(this, error);
    }
  }

  void _track(NetworkLimiter limiter) {
    if (_queues == null) _ownerWaits?.add(this);
    final queues = _queues ??= Map.identity();
    queues[limiter] = (queues[limiter] ?? 0) + 1;
  }

  void _release(NetworkLimiter limiter) {
    final queues = _queues!;
    final remaining = queues[limiter]! - 1;
    if (remaining > 0) {
      queues[limiter] = remaining;
    } else {
      queues.remove(limiter);
      if (queues.isEmpty) {
        _queues = null;
        _ownerWaits?.remove(this);
      }
    }
  }

  /// An owner able to cancel a queued send may fail it without consuming
  /// a turn. Already granted turns always count against the budget.
  Object? get queueCancellation => null;

  static LimiterWaitProbe? get _current {
    final probe = Zone.current[zoneKey];
    return probe is LimiterWaitProbe ? probe : null;
  }

  bool get isWaiting => waiting > 0 || _conditions.any((holds) => holds());

  /// Whether the send is waiting for its turn, or was let through so
  /// recently that a timeout most likely came from the wait (a frame
  /// released with only the attempt's margin left).
  bool get excusesTimeout =>
      isWaiting || (_heldUntil != null && _heldClock().isBefore(_heldUntil!));

  /// Marks the current zone's send as waiting; the returned function ends
  /// the wait (once). [margin] is how long after the end a timeout is still
  /// put down to the wait. [now] is the clock of whatever held it.
  static void Function() enter({
    Duration margin = const Duration(seconds: 3),
    DateTime Function()? now,
    bool Function()? whileTrue,
  }) {
    final probe = _current;
    if (probe == null) return () {};
    if (whileTrue == null) {
      probe.waiting++;
    } else {
      probe._conditions.add(whileTrue);
    }
    var open = true;
    return () {
      if (!open) return;
      open = false;
      if (whileTrue == null) {
        probe.waiting--;
      } else {
        probe._conditions.remove(whileTrue);
      }
      final clock = now ?? monotonicNow;
      probe._heldClock = clock;
      probe._heldUntil = clock().add(margin);
    };
  }

  /// Holds the current zone's send as waiting while [wait] is pending.
  static Future<T> hold<T>(
    Future<T> wait, {
    Duration margin = const Duration(seconds: 3),
    DateTime Function()? now,
  }) {
    final leave = enter(margin: margin, now: now);
    return wait.whenComplete(leave);
  }
}

/// Says the current send has taken its turn in the account's limiter
/// already (the carrier adapter did, so it could seal after it): a channel
/// that would take a turn for its next frame skips it, once.
class TurnToken {
  static const Object zoneKey = #conestTurnTaken;
  bool used = false;

  /// True, once, inside a send that carries a token.
  static bool take() {
    final token = Zone.current[zoneKey];
    if (token is TurnToken && !token.used) {
      token.used = true;
      return true;
    }
    return false;
  }
}

class _Waiter {
  _Waiter(this.cost, this.priority, this.deadline);

  // The timer can run in a different sender's zone.
  final LimiterWaitProbe? probe = LimiterWaitProbe._current;
  final int cost;
  final LimiterPriority priority;
  final DateTime deadline;
  final Completer<void> done = Completer<void>();
}

typedef LimiterTimerFactory = Timer Function(Duration after, void Function());

final Stopwatch _monotonicWatch = Stopwatch()..start();
final DateTime _monotonicBase = DateTime.now();

/// A clock that never goes back and never jumps when the user (or the
/// network time) sets the wall clock: the time the app started plus the
/// time it has run. Limiters measure their windows, gaps and rests on it;
/// a wait a server names is converted to a deadline on this clock when it is
/// received.
DateTime monotonicNow() => _monotonicBase.add(_monotonicWatch.elapsed);

class NetworkLimiter {
  NetworkLimiter(
    LimiterBudget budget, {
    DateTime Function()? now,
    LimiterTimerFactory? timer,
  }) : _budget = budget,
       _now = now ?? monotonicNow,
       _timerFactory = timer ?? Timer.new,
       _tokens = budget.burst.toDouble() {
    _refilledAt = _now();
  }

  /// Whether this limiter measures on the clock that never jumps (the
  /// default), not on the wall clock.
  @visibleForTesting
  bool get usesMonotonicClockForTesting => identical(_now, monotonicNow);

  LimiterBudget _budget;
  LimiterBudget get budget => _budget;
  final DateTime Function() _now;
  final LimiterTimerFactory _timerFactory;

  // Keep the provider's penalty independent of a slower configured pace.
  Duration _throttle = Duration.zero;
  Duration get _gap => _throttle > budget.gap ? _throttle : budget.gap;
  bool get isThrottled => _throttle > Duration.zero;
  double _tokens;
  late DateTime _refilledAt;
  DateTime? _restUntil;
  final _spent = ListQueue<(DateTime, int)>();
  int _spentCost = 0;
  // Only accounts with selectable quota windows retain a longer history.
  // A row contains no message, account or network identifiers.
  ({int capacity, Duration window, ListQueue<(DateTime, int)> rows})? _history;
  final _queue = ListQueue<_Waiter>();

  /// The cost of everything waiting (kept in step with [_queue]).
  int _queuedCost = 0;
  Timer? _timer;
  bool _closed = false;

  /// The gap in force now (grows when a server pushes back).
  Duration get currentGap => _gap;
  int get queueLength => _queue.length;

  // A granted action can still receive a late provider wait. Retiring its
  // account before completion would let the next sign-in forget that wait.
  int _running = 0;
  bool get hasOutstandingTurns => _running != 0 || _queue.isNotEmpty;

  /// Eviction must not discard charges that are outside the current short
  /// window but still count when the same account returns to a longer one.
  bool get hasQuotaDebt {
    final history = _history;
    if (history == null) return usedShare > 0;
    return history.rows.isNotEmpty &&
        history.rows.last.$1.isAfter(_now().subtract(history.window));
  }

  /// Keep one live limiter, including its wait, pending turns and late
  /// provider callbacks, while changing the same account's quota window.
  void _changeQuota(LimiterBudget next) {
    final history = _history;
    if (history == null ||
        (budget.window == next.window &&
            budget.quota == next.quota &&
            budget.burst == next.burst &&
            budget.gap == next.gap)) {
      return;
    }
    final now = _now();
    _sane(now);
    _refill(now);
    final retained = history.rows;
    final cutoff = now.subtract(history.window);
    while (retained.isNotEmpty && !retained.first.$1.isAfter(cutoff)) {
      retained.removeFirst();
    }
    final gap = _throttle > next.gap ? _throttle : next.gap;
    final plan = MeshOwner.quotaChange(
      rows: [
        for (final (at, cost) in retained)
          (now.difference(at).inMicroseconds, cost),
      ],
      gap: gap.inMicroseconds,
      burst: next.burst,
      quota: next.quota!,
      window: next.window.inMicroseconds,
      tokens: _tokens,
    );
    // At most the newest full quota can affect the next release. Rebuild
    // that suffix only, preserving exact timestamps and any partial row.
    final carry = <(DateTime, int)>[];
    var left = plan.spent;
    for (var i = retained.length - 1; i >= 0 && left > 0; i--) {
      final (at, cost) = retained.elementAt(i);
      final units = cost < left ? cost : left;
      carry.add((at, units));
      left -= units;
    }
    if (left != 0) throw StateError('Incomplete quota history');
    _budget = next;
    _tokens = plan.tokens;
    _spentCost = plan.spent;
    _spent
      ..clear()
      ..addAll(carry.reversed);
    _recheckQueue(now);
  }

  /// A single immediately available turn does not prove that the entire
  /// burst has refilled. Observing this never changes a rest or refill time.
  bool get burstIsFull {
    if (_gap <= Duration.zero) return true;
    final elapsed = _now().difference(_refilledAt);
    return !elapsed.isNegative &&
        _tokens + elapsed.inMicroseconds / _gap.inMicroseconds >= budget.burst;
  }

  /// Whether the account is resting because a server said so.
  bool get isResting => restRemaining > Duration.zero;

  DateTime? _boundedRest(DateTime now) {
    final until = _restUntil;
    return until != null && until.difference(now) > budget.maxRest
        ? now.add(budget.maxRest)
        : until;
  }

  /// Normalize a clock jump only on a write. Reading a route estimate or
  /// considering an idle slot for eviction must not alter any deadline.
  void _sane(DateTime now) {
    final rest = _restUntil = _boundedRest(now);
    if (_refilledAt.isAfter(now)) {
      _refilledAt = rest != null && rest.isAfter(now) ? rest : now;
    }
    final retained = _history?.rows;
    if (retained != null &&
        retained.isNotEmpty &&
        retained.last.$1.isAfter(now)) {
      final adjusted = [
        for (final (at, cost) in retained) (at.isAfter(now) ? now : at, cost),
      ];
      retained
        ..clear()
        ..addAll(adjusted);
    }
    if (_spent.isEmpty) return;
    var future = 0;
    while (_spent.isNotEmpty && _spent.last.$1.isAfter(now)) {
      future += _spent.removeLast().$2;
    }
    if (future > 0) _spent.addLast((now, future));
    final cutoff = now.subtract(budget.window);
    while (_spent.isNotEmpty && !_spent.first.$1.isAfter(cutoff)) {
      _spentCost -= _spent.removeFirst().$2;
    }
  }

  Duration get restRemaining {
    final now = _now();
    final until = _boundedRest(now);
    return until != null && until.isAfter(now)
        ? until.difference(now)
        : Duration.zero;
  }

  /// The share of the quota spent in the current window (0 without one).
  double get usedShare {
    final quota = budget.quota;
    if (quota == null || quota <= 0 || _spent.isEmpty) return 0;
    final cutoff = _now().subtract(budget.window);
    if (!_spent.last.$1.isAfter(cutoff)) return 0;
    var used = _spentCost;
    for (final (at, cost) in _spent) {
      if (at.isAfter(cutoff)) break;
      used -= cost;
    }
    return used / quota;
  }

  /// How long a send of [cost] would wait for its turn now.
  Duration get projectedWait => projectedWaitFor(1);

  /// How long the last of [sends] sends made now would wait for its turn,
  /// behind everything already waiting. For a byte-priced envelope with
  /// multiple indivisible frames use [projectedByteWait].
  Duration projectedWaitFor(int sends, {int cost = 1}) =>
      _projection(_now(), cost, sends > 1 ? sends - 1 : 0);

  /// Forecast a serial envelope, including its half-duplex pauses. The
  /// [idle] baseline uses the configured burst and an empty ledger to
  /// calculate how long even a free radio needs for a full envelope.
  Duration projectedByteWait(
    int frames,
    int Function(int index) costAt, {
    Duration spacing = Duration.zero,
    bool idle = false,
  }) {
    if (frames < 1) return Duration.zero;
    final quota = budget.quota;
    if (!budget.costInBytes || quota == null || quota <= 0) {
      return projectedWaitFor(frames);
    }
    final now = _now();
    if (frames == 1 && !idle) {
      return _projection(now, costAt(0).clamp(1, quota), 0);
    }
    return _byteSchedule(
      now,
      quota,
      frames,
      costAt,
      spacing: spacing,
      idle: idle,
    );
  }

  Duration _byteSchedule(
    DateTime now,
    int quota,
    int frames,
    int Function(int index) costAt, {
    Duration spacing = Duration.zero,
    bool idle = false,
    _Waiter? displaced,
  }) {
    final queued = idle ? 0 : _queue.length - (displaced == null ? 0 : 1);
    if (frames > MeshOwner.maxProjection - queued) {
      return const Duration(microseconds: MeshOwner.maxDelay);
    }
    final window = budget.window.inMicroseconds;
    final rest = idle ? null : _boundedRest(now);
    Iterable<(int, int)> rows() sync* {
      if (!idle) {
        for (final (at, spent) in _spent) {
          final age = at.isAfter(now) ? 0 : now.difference(at).inMicroseconds;
          yield (age < window ? window - age : 0, spent);
        }
        for (final waiter in _queue) {
          if (!identical(waiter, displaced)) yield (0, waiter.cost);
        }
      }
      final pause = spacing.isNegative ? 0 : spacing.inMicroseconds;
      for (var index = 0; index < frames; index++) {
        yield (index == 0 ? 0 : pause, costAt(index).clamp(1, quota));
      }
    }

    return Duration(
      microseconds: MeshOwner.byteWait(
        rows: rows(),
        spent: idle ? 0 : _spent.length,
        pending: queued + frames,
        quota: quota,
        gap: (idle ? budget.gap : _gap).inMicroseconds,
        elapsed: idle ? 0 : now.difference(_refilledAt).inMicroseconds,
        tokens: idle ? budget.burst.toDouble() : _tokens,
        rest: rest != null && rest.isAfter(now)
            ? rest.difference(now).inMicroseconds
            : 0,
        window: window,
        burst: budget.burst,
      ),
    );
  }

  Duration _projection(
    DateTime now,
    int cost,
    int extra, {
    _Waiter? displaced,
  }) {
    const longest = Duration(microseconds: MeshOwner.maxDelay);
    final queued = _queue.length - (displaced == null ? 0 : 1);
    if (extra > MeshOwner.maxDelay - queued) return longest;
    final quota = budget.quota;
    var charged = 1;
    var windows = 0;
    if (quota != null && quota > 0) {
      final queuedCost = _queuedCost - (displaced?.cost ?? 0);
      final mine = cost < 1 ? 1 : cost;
      // A byte quota cannot split an earlier turn over two windows.
      // Keep isolated and under-budget reads allocation free.
      if (budget.costInBytes &&
          extra == 0 &&
          queued > 0 &&
          mine <= quota &&
          queuedCost > quota - mine - _spentCost) {
        return _byteSchedule(now, quota, 1, (_) => mine, displaced: displaced);
      }
      final units = budget.costInBytes ? 0 : extra;
      if (mine > MeshOwner.maxDelay - queuedCost - units) return longest;
      final total = queuedCost + mine + units;
      // An earlier frame can be paced while a quota unit is still
      // expiring. Only simulate when the unit-cost queue crosses that
      // boundary. Byte-priced traffic has different packing rules.
      if (!budget.costInBytes &&
          queuedCost == queued &&
          mine == 1 &&
          total > 1 &&
          total > quota - _spentCost &&
          total <= MeshOwner.maxProjection &&
          quota <= MeshOwner.maxProjection) {
        final slots = List<int>.filled(quota, 0);
        var index = quota - _spentCost;
        final window = budget.window.inMicroseconds;
        for (final (at, spent) in _spent) {
          final age = at.isAfter(now) ? 0 : now.difference(at).inMicroseconds;
          if (age < window) slots.fillRange(index, index + spent, window - age);
          index += spent;
        }
        final rest = _boundedRest(now);
        return Duration(
          microseconds: MeshOwner.windowWait(
            releases: slots,
            frames: total,
            gap: _gap.inMicroseconds,
            elapsed: now.difference(_refilledAt).inMicroseconds,
            tokens: _tokens,
            rest: rest != null && rest.isAfter(now)
                ? rest.difference(now).inMicroseconds
                : 0,
            window: window,
            burst: budget.burst,
          ),
        );
      }
      charged = total > quota ? quota : total;
      windows = (total - 1) ~/ quota;
    }
    return _turnWait(now, charged, windows: windows, ahead: queued + extra);
  }

  /// Whether the dispatcher should prefer another route: resting, a turn
  /// that is more than [LimiterBudget.comfortWait] away, most of the quota
  /// spent, or a queue half full.
  bool get nearLimit =>
      !_closed &&
      (isResting ||
          projectedWait > budget.comfortWait ||
          usedShare >= 0.8 ||
          _queue.length * 2 >= budget.maxQueue);

  /// Waits for this send's turn. Throws [LimiterRefused] when the turn would
  /// come after [maxWait] (default [LimiterBudget.maxWait]), when the queue
  /// is full of sends that rank at least as high, or when it is displaced or
  /// expires while waiting. [cost] counts against the quota.
  Future<void> acquire({
    int cost = 1,
    Duration? maxWait,
    LimiterPriority priority = LimiterPriority.interactive,
  }) async {
    if (_closed) throw const LimiterRefused(LimiterRefusal.closed);
    // Retirement can precede this frame's first queue entry. Check the
    // live owner even for an immediately available turn.
    final cancelled = LimiterWaitProbe._current?.queueCancellation;
    if (cancelled != null) throw cancelled;
    if (_closed) throw const LimiterRefused(LimiterRefusal.closed);
    final now = _now();
    _sane(now);
    final quota = budget.quota;
    final charged = quota == null
        ? (cost < 1 ? 1 : cost)
        : (cost < 1 ? 1 : (cost > quota ? quota : cost));
    final deadline = now.add(maxWait ?? budget.maxWait);
    final first = _earliest(now, charged);
    if (_queue.isEmpty && !first.isAfter(now)) {
      _start(now, charged);
      return;
    }
    final full = _queue.length >= budget.maxQueue;
    final displaced = full ? _replacement(now, priority) : null;
    // A displaced turn contributes neither bytes nor a gap. Do not
    // actually displace it until the replacement can meet its deadline.
    final wait = _projection(now, charged, 0, displaced: displaced);
    if (wait > deadline.difference(now)) {
      throw LimiterRefused(LimiterRefusal.wouldWait, retryIn: wait);
    }
    if (full && displaced == null) {
      throw const LimiterRefused(LimiterRefusal.queueFull);
    }
    if (displaced != null) {
      _drop(displaced);
      final reason = displaced.deadline.isBefore(now)
          ? LimiterRefusal.expired
          : LimiterRefusal.shed;
      displaced.done.completeError(LimiterRefused(reason));
    }
    final waiter = _Waiter(charged, priority, deadline);
    _queue.add(waiter);
    waiter.probe?._track(this);
    _queuedCost += charged;
    _arm();
    // The send that asked is told it is waiting for its turn (radios get a
    // longer margin: their frames wait behind a serial queue too).
    return LimiterWaitProbe.hold(
      waiter.done.future,
      margin: budget.costInBytes
          ? const Duration(seconds: 30)
          : const Duration(seconds: 3),
      now: _now,
    );
  }

  /// [acquire], then [action]; a server's slow-down in its error is obeyed
  /// ([pushedBack]) and a send that goes through eases the gap.
  Future<T> run<T>(
    Future<T> Function() action, {
    int cost = 1,
    Duration? maxWait,
    LimiterPriority priority = LimiterPriority.interactive,
  }) async {
    _running++;
    try {
      await acquire(cost: cost, maxWait: maxWait, priority: priority);
      try {
        final result = await action();
        succeeded();
        return result;
      } catch (error) {
        final slow = serverSlowDownOf(error);
        if (slow != null) pushedBack(retryAfter: slow);
        rethrow;
      }
    } finally {
      _running--;
    }
  }

  /// A send went through: the gap eases back towards the budget's.
  void succeeded() {
    if (_throttle == Duration.zero) return;
    if (_throttle <= budget.gap) {
      _throttle = Duration.zero;
      return;
    }
    final now = _now();
    _sane(now);
    _refill(now);
    final eased = _gap * 3 ~/ 4;
    _throttle = eased > budget.gap ? eased : Duration.zero;
    _arm();
  }

  /// A server asked to slow down. With [retryAfter] (a named wait) the
  /// account rests exactly that long (at most [LimiterBudget.maxRest]);
  /// without one the gap doubles, up to [LimiterBudget.maxGap].
  void pushedBack({Duration? retryAfter}) {
    final now = _now();
    _sane(now);
    if (retryAfter != null && retryAfter > Duration.zero) {
      final rest = retryAfter > budget.maxRest ? budget.maxRest : retryAfter;
      final until = now.add(rest);
      final current = _restUntil;
      if (current == null || until.isAfter(current)) _restUntil = until;
      // The bucket does not refill while resting, nor hand out its whole
      // burst the moment the rest ends.
      _tokens = 0;
      _refilledAt = _restUntil!;
    } else {
      _refill(now);
      final base = _gap > Duration.zero
          ? _gap
          : const Duration(milliseconds: 250);
      final doubled = base * 2;
      _throttle = doubled > budget.maxGap ? budget.maxGap : doubled;
      // The slower pace starts now, not after the burst left in the bucket.
      _tokens = 0;
    }
    _recheckQueue(now);
  }

  void _recheckQueue(DateTime now) {
    // Sends that cannot get their turn before their deadline give way now.
    final earliest = _earliest(now, 1);
    for (final waiter in List.of(_queue)) {
      if (earliest.isAfter(waiter.deadline)) {
        _drop(waiter);
        waiter.done.completeError(
          LimiterRefused(
            LimiterRefusal.wouldWait,
            retryIn: earliest.difference(now),
          ),
        );
      }
    }
    _arm();
  }

  /// Fails everything waiting; later sends are refused.
  void close() {
    _closed = true;
    _timer?.cancel();
    _timer = null;
    while (_queue.isNotEmpty) {
      final waiter = _queue.removeFirst();
      _dequeued(waiter);
      waiter.done.completeError(const LimiterRefused(LimiterRefusal.closed));
    }
  }

  // Making room: first anything past its deadline, then the oldest bulk send
  // (only for an interactive one).
  _Waiter? _replacement(DateTime now, LimiterPriority incoming) {
    _Waiter? oldestBulk;
    for (final waiter in _queue) {
      if (waiter.deadline.isBefore(now)) return waiter;
      if (incoming == LimiterPriority.interactive &&
          waiter.priority == LimiterPriority.bulk) {
        oldestBulk ??= waiter;
      }
    }
    return oldestBulk;
  }

  void _dequeued(_Waiter waiter) {
    _queuedCost -= waiter.cost;
    waiter.probe?._release(this);
  }

  void _drop(_Waiter waiter) {
    if (_queue.remove(waiter)) _dequeued(waiter);
  }

  void _cancelQueued(LimiterWaitProbe probe, Object error) {
    _queue.removeWhere((waiter) {
      if (!identical(waiter.probe, probe)) return false;
      _dequeued(waiter);
      waiter.done.completeError(error);
      return true;
    });
    _arm();
  }

  void _refill(DateTime now) {
    // Another in-flight action may have succeeded after a named wait.
    if (_restUntil?.isAfter(now) == true) return;
    if (_gap > Duration.zero) {
      final elapsed = now.difference(_refilledAt);
      if (!elapsed.isNegative) {
        _tokens = (_tokens + elapsed.inMicroseconds / _gap.inMicroseconds)
            .clamp(0, budget.burst.toDouble())
            .toDouble();
      }
    } else {
      _tokens = budget.burst.toDouble();
    }
    _refilledAt = now;
  }

  /// When a send of [cost] may start, ignoring the queue. Read-only,
  /// including after a jump in the caller's clock.
  DateTime _earliest(DateTime now, int cost) => now.add(_turnWait(now, cost));

  Duration _turnWait(DateTime now, int cost, {int windows = 0, int ahead = 0}) {
    final rest = _boundedRest(now);
    final quota = budget.quota;
    var quotaWait = 0;
    if (quota != null && _spentCost > quota - cost) {
      var used = _spentCost;
      for (final (start, spent) in _spent) {
        used -= spent;
        final age = start.isAfter(now)
            ? 0
            : now.difference(start).inMicroseconds;
        final remaining = budget.window.inMicroseconds - age;
        if (remaining > quotaWait) quotaWait = remaining;
        if (used <= quota - cost) break;
      }
    }
    final resting = rest != null && rest.isAfter(now);
    if (!resting && _gap == Duration.zero && windows == 0) {
      return Duration(microseconds: quotaWait);
    }
    return Duration(
      microseconds: MeshOwner.turn(
        gap: _gap.inMicroseconds,
        elapsed: now.difference(_refilledAt).inMicroseconds,
        tokens: _tokens,
        rest: resting ? rest.difference(now).inMicroseconds : 0,
        quotaWait: quotaWait,
        window: budget.window.inMicroseconds,
        windows: windows,
        ahead: ahead,
        burst: budget.burst,
      ),
    );
  }

  void _start(DateTime now, int cost) {
    _refill(now);
    if (_gap > Duration.zero) {
      _tokens = _tokens >= 1 ? _tokens - 1 : 0;
    }
    if (budget.quota != null) {
      var row = (now, cost);
      final history = _history;
      if (history != null) {
        if (history.rows.length == history.capacity) history.rows.removeFirst();
        history.rows.addLast(row);
      }
      _spentCost += cost;
      if (_spent.isNotEmpty && _spent.last.$1 == now) {
        row = (now, cost + _spent.removeLast().$2);
      } else if (_spent.length == 4096) {
        // Bound memory without discarding live debt or repeatedly moving
        // one growing oldest bucket. Adjacent pairs expire at the later
        // timestamp. Compaction runs at most once per 2048 new timestamps.
        for (var pair = 0; pair < 2048; pair++) {
          final first = _spent.removeFirst();
          final second = _spent.removeFirst();
          _spent.addLast((second.$1, first.$2 + second.$2));
        }
      }
      _spent.addLast(row);
    }
  }

  void _arm() {
    _timer?.cancel();
    _timer = null;
    if (_queue.isEmpty || _closed) return;
    final now = _now();
    var at = _earliest(now, _queue.first.cost);
    // Wake for the first deadline too, to let that send go.
    for (final waiter in _queue) {
      if (waiter.deadline.isBefore(at)) at = waiter.deadline;
    }
    var delay = at.difference(now);
    if (delay < const Duration(milliseconds: 1)) {
      delay = const Duration(milliseconds: 1);
    }
    _timer = _timerFactory(delay, _pump);
  }

  void _pump() {
    _timer = null;
    if (_closed) return;
    final now = _now();
    _sane(now);
    // The head may start when its turn has come; whoever missed their
    // deadline gives way.
    var progressed = true;
    while (progressed && _queue.isNotEmpty) {
      progressed = false;
      final head = _queue.first;
      if (head.deadline.isBefore(now)) {
        _dequeued(_queue.removeFirst());
        head.done.completeError(const LimiterRefused(LimiterRefusal.expired));
        progressed = true;
        continue;
      }
      if (!_earliest(now, head.cost).isAfter(now)) {
        _dequeued(_queue.removeFirst());
        final cancelled = head.probe?.queueCancellation;
        if (cancelled != null) {
          head.done.completeError(cancelled);
        } else {
          _start(now, head.cost);
          head.done.complete();
        }
        progressed = true;
      }
    }
    // Others behind the head that missed their deadline.
    for (final waiter in List.of(_queue)) {
      if (waiter.deadline.isBefore(now)) {
        _drop(waiter);
        waiter.done.completeError(const LimiterRefused(LimiterRefusal.expired));
      }
    }
    _arm();
  }
}

/// The limiters of the accounts this device has, by key; the least recently
/// used go first when there are many.
class LimiterBook {
  LimiterBook({this.maxLimiters = 64, DateTime Function()? now}) : _now = now;

  final int maxLimiters;
  final DateTime Function()? _now;
  final Map<String, NetworkLimiter> _limiters = {};

  int get length => _limiters.length;

  /// [retainFor] opts into switching message quotas on the same account.
  /// Its quota and window cover all policies selectable by that account.
  NetworkLimiter forAccount(
    String key,
    LimiterBudget budget, {
    LimiterBudget? retainFor,
  }) {
    final existing = _limiters[key];
    if (retainFor != null) {
      final capacity = retainFor.quota ?? 0;
      final quota = budget.quota ?? 0;
      if (budget.costInBytes ||
          budget.gap <= Duration.zero ||
          budget.burst < 1 ||
          budget.burst > MeshOwner.maxProjection ||
          quota < 1 ||
          quota > capacity ||
          capacity > MeshOwner.maxProjection ||
          budget.window <= Duration.zero ||
          budget.window > retainFor.window) {
        throw ArgumentError('Invalid quota history');
      }
      if (existing != null) {
        final history = existing._history;
        if (history == null ||
            history.capacity != capacity ||
            history.window != retainFor.window) {
          throw StateError('Changed quota history bounds');
        }
        existing._changeQuota(budget);
      }
    }
    if (existing != null) {
      _limiters.remove(key);
      return _limiters[key] = existing;
    }
    final limiter = NetworkLimiter(budget, now: _now);
    if (retainFor != null) {
      limiter._history = (
        capacity: retainFor.quota!,
        window: retainFor.window,
        rows: ListQueue(),
      );
    }
    _limiters[key] = limiter;
    while (_limiters.length > maxLimiters) {
      final oldest = _limiters.keys.first;
      _limiters.remove(oldest)?.close();
    }
    return limiter;
  }

  NetworkLimiter? peek(String key) => _limiters[key];

  void remove(String key) => _limiters.remove(key)?.close();

  void close() {
    for (final limiter in _limiters.values) {
      limiter.close();
    }
    _limiters.clear();
  }
}

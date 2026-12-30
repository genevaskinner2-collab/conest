import 'dart:async';

/// One background route scan at a time. Interface transitions invalidate
/// the old scan immediately. A burst owns one trailing timer and at most
/// one pending scan while the previous asynchronous check unwinds.
final class QuietRouteChecks {
  QuietRouteChecks({required this.allowed, required this.run});

  final bool Function() allowed;
  final Future<void> Function(String reason, bool Function() current) run;

  static const _settle = Duration(seconds: 5);
  static const _interval = Duration(minutes: 30);
  static const _cooldown = Duration(minutes: 10);
  static const maxContacts = 5;

  Timer? _timer;
  Object _generation = Object();
  Object? _active;
  String? _pending;
  DateTime? _lastPeriodic;
  final _checkedAt = <String, DateTime>{};

  Set<String> get checked => _checkedAt.keys.toSet();

  bool due(String deviceId, DateTime now) {
    final last = _checkedAt[deviceId];
    // A wall-clock correction must not leave the contact waiting for a
    // future timestamp. The next claim starts its normal cooldown again.
    return last == null ||
        now.isBefore(last) ||
        now.difference(last) >= _cooldown;
  }

  bool claim(String deviceId, DateTime now) {
    if (!due(deviceId, now)) return false;
    _checkedAt[deviceId] = now;
    return true;
  }

  void forget(String deviceId) => _checkedAt.remove(deviceId);

  /// Driven by existing upkeep. Idle devices acquire no new periodic timer.
  void periodic(DateTime now) {
    final last = _lastPeriodic;
    if (last == null || now.isBefore(last)) {
      _lastPeriodic = now;
      return;
    }
    if (now.difference(last) < _interval) return;
    _lastPeriodic = now;
    if (_timer != null || _pending != null) return;
    unawaited(_request('periodic'));
  }

  void networkChanged(String label, {required bool offline}) {
    cancel();
    if (offline) return;
    _timer = Timer(_settle, () {
      _timer = null;
      unawaited(_request('network change ($label)'));
    });
  }

  Future<void> _request(String reason) async {
    if (!allowed()) return;
    if (_active != null) {
      _pending = reason;
      return;
    }
    final network = _generation;
    final turn = _active = Object();
    bool current() =>
        identical(turn, _active) &&
        identical(network, _generation) &&
        allowed();
    try {
      await run(reason, current);
    } finally {
      if (identical(turn, _active)) {
        _active = null;
        final pending = _pending;
        _pending = null;
        if (pending != null) unawaited(_request(pending));
      }
    }
  }

  void cancel() {
    _generation = Object();
    _timer?.cancel();
    _timer = null;
    _pending = null;
  }

  /// A different profile starts with its own cooldowns and cannot be held
  /// up by a call belonging to the former profile.
  void reset() {
    cancel();
    _active = null;
    _lastPeriodic = null;
    _checkedAt.clear();
  }
}

/// A network change supersedes queued contact work. Old requests keep their
/// slots until they unwind, so repeated interface events cannot multiply the
/// number of live sends. No timer or future is allocated per waiting peer.
final class RouteRefresh<T> {
  Object? _owner;
  void Function()? _resume;
  int _busy = 0;

  void cancel() {
    _owner = null;
    _resume = null;
  }

  void replace(
    Iterable<T> contacts, {
    required int parallelism,
    required bool Function() allowed,
    required Future<void> Function(T peer, bool Function() current) check,
  }) {
    cancel();
    if (parallelism <= 0 || !allowed()) return;
    final limit = parallelism.clamp(1, 8);
    final owner = _owner = Object();
    final pending = contacts.iterator;
    bool current() => identical(owner, _owner) && allowed();

    Future<void> run(T peer) async {
      var active = true;
      try {
        // A late callback must not borrow a sibling's still active turn.
        await Future<void>.sync(() => check(peer, () => active && current()));
      } finally {
        active = false;
        _busy--;
        _resume?.call();
      }
    }

    void fill() {
      while (_busy < limit && current()) {
        if (!pending.moveNext()) {
          // The last requests still need a valid handoff check.
          _resume = null;
          return;
        }
        _busy++;
        unawaited(run(pending.current));
      }
      if (identical(owner, _owner) && !allowed()) cancel();
    }

    _resume = fill;
    fill();
  }
}

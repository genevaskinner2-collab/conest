/// Cold mode (M25 follow-up): the transports that are not needed right now
/// are stopped outright, not just polled less. One light push stays (the
/// Conest relay's subscription, which the controller keeps), the chat
/// networks keep syncing themselves, and everything else wakes only
///
/// - on a timer, every few minutes (or never: manual refresh only),
/// - when the user refreshes,
/// - to send, for the routes the message needs, and then lingers a little
///   for receipts and replies before going cold again.
library;

import 'dart:async';

import 'cold_policy.dart';

/// What the user says about one transport while cold mode is on.
/// Stored by name; new values are appended.
enum ColdTransportMode {
  /// Stopped while not needed (the default in cold mode).
  cold,

  /// Never stopped.
  alwaysOn,

  /// Never started while cold mode is on.
  off;

  static ColdTransportMode parse(Object? name) => values.firstWhere(
    (value) => value.name == name,
    orElse: () => ColdTransportMode.cold,
  );
}

/// How often a cold device looks for news. Zero is manual only.
const List<int> coldWakeMinuteChoices = [0, 5, 15, 30, 60];
const int defaultColdWakeMinutes = 15;

/// Clamps a stored value to a known choice.
int normalizeColdWakeMinutes(Object? value) {
  final minutes = value is num ? value.toInt() : defaultColdWakeMinutes;
  return coldWakeMinuteChoices.contains(minutes)
      ? minutes
      : defaultColdWakeMinutes;
}

/// One thing cold mode can stop and start: a transport's connections.
class ColdHandle {
  ColdHandle({
    required this.id,
    required this.start,
    required this.stop,
    this.exempt = false,
  });

  /// The transport's name ("iroh", "nostr", "lan", …).
  final String id;
  Future<void> Function() start;
  Future<void> Function() stop;

  /// A chat network that syncs by itself: never touched.
  bool exempt;

  /// Whether it runs now.
  bool up = true;
}

class ColdMode {
  ColdMode({
    DateTime Function()? now,
    this.lingerAfterSend = const Duration(seconds: 60),
    this.holdAfterWake = const Duration(seconds: 30),
    this.fetch,
    this.wakeEvery = _minutes,
  }) : _now = now ?? DateTime.now;

  static Duration _minutes(int minutes) => Duration(minutes: minutes);

  /// How long [configure]'s wake minutes are (tests make them short).
  Duration Function(int minutes) wakeEvery;

  final DateTime Function() _now;

  /// How long routes woken to send stay up for receipts and replies.
  Duration lingerAfterSend;

  /// How long routes woken to look for news stay up.
  Duration holdAfterWake;

  /// Asked to look for news once the routes are up (a poll of the relays
  /// and a group catch-up).
  final Future<void> Function()? fetch;

  /// The user's choice per transport id; unknown ids are cold.
  ColdTransportMode Function(String id) modeOf = (_) => ColdTransportMode.cold;

  /// Told when something the screens show changed.
  void Function()? onChanged;

  /// Told when a transport would not start or stop.
  void Function(String id, Object error)? onError;

  /// Whether the transport [id] is in use right now (a call over it, a file
  /// moving): it is not stopped while this says so.
  bool Function(String id)? inUse;

  /// How long to wait before looking again whether a transport in use is
  /// free.
  Duration inUseRecheck = const Duration(seconds: 10);

  /// When something awaits an answer (a message, a receipt, a group
  /// update) the earliest it should be tried again; null when nothing
  /// does. Cold mode wakes for it between the timed checks.
  DateTime? Function()? retryDue;

  /// Runs the retry pass when the timer fired for a retry rather than a
  /// check: no route is held for it; sending wakes what it needs.
  Future<void> Function()? retryWake;

  /// The longest a route in use is kept up past its stay without a check
  /// that it is still in use (a transfer stuck on an offline sender).
  Duration maxDeferral = const Duration(minutes: 10);
  final Map<String, DateTime> _deferredSince = {};

  /// When the last wake (check or retry) happened.
  DateTime? get lastWakeAt => _lastWakeAt;

  /// The least time between two wakes for retries.
  Duration retryEvery = const Duration(minutes: 1);

  final Map<String, ColdHandle> _handles = {};
  final Map<String, Timer> _sleepTimers = {};
  final Map<String, DateTime> _sleepAt = {};
  final Map<String, Future<void>> _busy = {};
  Timer? _timer;
  int? _armedAt;
  Object _generation = Object();
  Future<void>? _refreshing;
  bool _retrying = false;
  int retryRound = 0;
  Duration? _interval;
  bool _active = false;
  bool _disposed = false;
  DateTime? _lastCheckedAt;
  DateTime? _checkAt;
  DateTime? _lastWakeAt;

  bool get active => _active;

  /// Something outside started every transport (the connectivity flags were
  /// applied): they count as up again, and cold ones are stopped next.
  void markAllUp() {
    _clearHolds();
    for (final handle in _handles.values) {
      handle.up = true;
    }
  }

  void _clearHolds() {
    for (final timer in _sleepTimers.values) {
      timer.cancel();
    }
    _sleepTimers.clear();
    _sleepAt.clear();
    _deferredSince.clear();
  }

  /// When cold mode last looked for news (a timer, a refresh or leaving it).
  DateTime? get lastCheckedAt => _lastCheckedAt;

  /// When the timer looks next; null for manual only or when not cold.
  DateTime? get nextCheckAt => _checkAt;

  /// Ids of the transports that run now.
  Set<String> get upIds => {
    for (final handle in _handles.values)
      if (handle.up) handle.id,
  };

  /// Ids of the transports cold mode manages.
  Set<String> get handleIds => _handles.keys.toSet();

  /// The set of things to manage. A handle seen before is kept as it is
  /// (with its state and its timers) and only gets the new way to start and
  /// stop.
  void setHandles(Iterable<ColdHandle> handles) {
    if (_disposed) return;
    final next = {for (final handle in handles) handle.id: handle};
    for (final id in _handles.keys.toList()) {
      if (!next.containsKey(id)) {
        _clearHold(id);
        _handles.remove(id);
      }
    }
    for (final handle in next.values) {
      final old = _handles[handle.id];
      if (old != null && old.exempt == handle.exempt) {
        old
          ..start = handle.start
          ..stop = handle.stop;
        continue;
      }
      _clearHold(handle.id);
      _handles[handle.id] = handle;
      if (_active && !handle.exempt) unawaited(_reconcile(handle));
    }
  }

  void _clearHold(String id) {
    _sleepTimers.remove(id)?.cancel();
    _sleepAt.remove(id);
    _deferredSince.remove(id);
  }

  /// Whether the transport [id] is stopped by cold mode now (and so must
  /// not be started by anything else).
  bool isCold(String id) {
    if (!_active) return false;
    final handle = _handles[id];
    return handle != null && !handle.exempt && !handle.up;
  }

  /// Turns cold mode on or off, and sets how often it looks for news
  /// (zero: never by itself).
  Future<void> configure({
    required bool active,
    required int wakeMinutes,
  }) async {
    if (_disposed) return;
    final interval = wakeMinutes <= 0 ? null : wakeEvery(wakeMinutes);
    final entering = active && !_active;
    final changed = _active != active || interval != _interval;
    if (!active && !_active) return;
    if (_active != active) _invalidateWake();
    _interval = interval;
    _active = active;
    if (entering) {
      _lastCheckedAt = _lastWakeAt = _now();
    }
    if (!active) _clearHolds();
    if (changed) {
      _checkAt = !active || interval == null ? null : _now().add(interval);
    }
    final generation = _generation;
    for (final handle in _handles.values.toList()) {
      if (!identical(generation, _generation)) return;
      await _reconcile(handle);
    }
    if (!identical(generation, _generation)) return;
    _armTimer();
    if (changed) onChanged?.call();
  }

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
    _armedAt = null;
  }

  void _invalidateWake() {
    _generation = Object();
    _cancelTimer();
    _refreshing = null;
    _retrying = false;
  }

  /// Profile-owned timers and queued route decisions cannot be reused by
  /// a replacement identity, even when it uses the same transport names.
  void retire() {
    _invalidateWake();
    _clearHolds();
    _handles.clear();
    _lastWakeAt = _checkAt = _lastCheckedAt = null;
    _active = false;
    retryRound = 0;
  }

  void _armTimer() {
    if (!_active || _disposed || _refreshing != null || _retrying) return;
    final now = _now();
    final due = coldDeadline(
      check: _checkAt,
      retry: retryDue?.call(),
      last: _lastWakeAt ?? now,
      spacing: retryEvery,
      round: retryRound,
    );
    if (due == _armedAt) return;
    _cancelTimer();
    if (due == null) return;
    _armedAt = due;
    final wait = Duration(microseconds: due - now.microsecondsSinceEpoch);
    final generation = _generation;
    _timer = Timer(wait.isNegative ? Duration.zero : wait, () {
      if (!identical(generation, _generation) || _armedAt != due) return;
      _cancelTimer();
      final now = _now();
      if (now.microsecondsSinceEpoch < due) {
        _armTimer();
        return;
      }
      final check = _checkAt;
      if (check == null || check.isAfter(now)) {
        if (retryDue?.call() == null) {
          _armTimer();
          return;
        }
        final retry = retryWake;
        if (retry != null) {
          _retrying = true;
          _lastWakeAt = now;
          unawaited(
            Future.sync(retry).catchError((Object _) {}).whenComplete(() {
              if (!identical(generation, _generation)) return;
              _retrying = false;
              _armTimer();
            }),
          );
          return;
        }
      }
      unawaited(refresh().catchError((Object _) {}));
    });
  }

  /// Something now awaits a retry or the last outstanding item settled.
  void rearm() => _armTimer();

  /// The timer and simultaneous user requests share a single fetch.
  Future<void> refresh() {
    if (_disposed) return Future.value();
    final active = _refreshing;
    if (active != null) return active;
    _cancelTimer();
    final generation = _generation;
    final flight = Completer<void>();
    _refreshing = flight.future;
    _refresh(generation).then(flight.complete, onError: flight.completeError);
    return flight.future;
  }

  Future<void> _refresh(Object generation) async {
    bool current() => identical(generation, _generation);
    try {
      if (_active) {
        _lastWakeAt = _now();
        for (final handle in _handles.values.toList()) {
          if (!current()) return;
          await _hold(handle, holdAfterWake);
        }
      }
      if (current()) await fetch?.call();
    } finally {
      if (current()) {
        _refreshing = null;
        _lastCheckedAt = _now();
        final interval = _interval;
        _checkAt = !_active || interval == null ? null : _now().add(interval);
        _armTimer();
        onChanged?.call();
      }
    }
  }

  Future<void> wakeFor(Iterable<String> ids, {Duration? linger}) async {
    if (!_active || _disposed) return;
    final generation = _generation;
    for (final id in ids) {
      if (!identical(generation, _generation)) return;
      final handle = _handles[id];
      if (handle != null) await _hold(handle, linger ?? lingerAfterSend);
    }
  }

  ColdPolicy _policy(ColdHandle handle) {
    if (handle.exempt) return ColdPolicy.exempt;
    if (!_active) return ColdPolicy.alwaysOn;
    return switch (modeOf(handle.id)) {
      ColdTransportMode.alwaysOn => ColdPolicy.alwaysOn,
      ColdTransportMode.cold => ColdPolicy.idle,
      ColdTransportMode.off => ColdPolicy.off,
    };
  }

  bool _current(ColdHandle handle) =>
      !_disposed && identical(_handles[handle.id], handle);

  Future<void> _hold(ColdHandle handle, Duration duration) async {
    if (!_current(handle) || _policy(handle) != ColdPolicy.idle) return;
    final id = handle.id;
    _deferredSince.remove(id);
    if (!handle.up || _busy.containsKey(id)) {
      // A slow start cannot consume the send's entire reply window.
      final generation = _generation;
      _sleepTimers.remove(id)?.cancel();
      _sleepAt.putIfAbsent(id, _now);
      await _reconcile(handle);
      if (!identical(generation, _generation) ||
          !_current(handle) ||
          !_sleepAt.containsKey(id)) {
        return;
      }
    }
    final now = _now();
    final current = _sleepAt[id];
    final until = now.add(duration);
    if (current == null || until.isAfter(current)) {
      _sleepAt[id] = until;
      _schedule(handle, duration);
    } else if (!_sleepTimers.containsKey(id)) {
      _schedule(handle, current.difference(now));
    }
  }

  void _schedule(ColdHandle handle, Duration delay) {
    final id = handle.id;
    _sleepTimers.remove(id)?.cancel();
    _sleepTimers[id] = Timer(delay, () {
      if (!_current(handle)) return;
      _sleepTimers.remove(id);
      _sleepAt.remove(id);
      unawaited(_reconcile(handle));
    });
  }

  /// Re-read permissions and liveness after every earlier start or stop.
  Future<void> _reconcile(ColdHandle handle) => _serial(handle.id, () async {
    if (!_current(handle)) return;
    final id = handle.id;
    final policy = _policy(handle);
    if (policy != ColdPolicy.idle) _clearHold(id);
    final held = _sleepAt.containsKey(id);
    final since = _deferredSince[id];
    final canDefer = policy == ColdPolicy.idle && handle.up && !held;
    final action = coldRoute(
      policy,
      up: handle.up,
      held: held,
      inUse: canDefer && (inUse?.call(id) ?? false),
      age: since == null ? Duration.zero : _now().difference(since),
      cap: maxDeferral,
      step: inUseRecheck,
    );
    if (action > 0) {
      _deferredSince.putIfAbsent(id, _now);
      _schedule(handle, Duration(microseconds: action));
      return;
    }
    if (action == coldKeep) return;
    _deferredSince.remove(id);
    // LAN and native starts consult isCold themselves.
    handle.up = action == coldStart;
    try {
      await (handle.up ? handle.start() : handle.stop());
    } catch (error) {
      if (!_current(handle)) return;
      handle.up = false;
      onError?.call(id, error);
    }
    if (_current(handle)) onChanged?.call();
  });

  /// One start or stop of a transport at a time.
  Future<void> _serial(String id, Future<void> Function() work) {
    final previous = _busy[id] ?? Future<void>.value();
    final next = previous.catchError((Object _) {}).then((_) => work());
    _busy[id] = next;
    return next.whenComplete(() {
      if (identical(_busy[id], next)) _busy.remove(id);
    });
  }

  void dispose() {
    _disposed = true;
    retire();
  }
}

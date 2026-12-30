import 'dart:async';

import 'limits/network_limiter.dart';

/// One run of a bot connection. A later start owns its own API, queue and
/// waits. Closing releases callers even if the old transport never replies.
final class BotCarrierSession<T> {
  BotCarrierSession({
    required this.api,
    required String label,
    required Duration spacing,
    Future<void> Function(Duration)? wait,
  }) : _label = label,
       _spacing = spacing,
       _wait = wait;

  final T api;
  final String _label;
  final Duration _spacing;
  final Future<void> Function(Duration)? _wait;
  final _cancel = <void Function()>{};
  bool _active = true;
  bool get active => _active;
  Future<void> _tail = Future.value();
  int _queued = 0;
  bool _resting = false;

  StateError _stopped() => StateError('$_label is not running.');

  /// Invalidate before closing the API. Only the current poll and send
  /// can have a network operation or delay outstanding.
  void close() {
    if (!_active) return;
    _active = false;
    for (final cancel in _cancel.toList(growable: false)) {
      cancel();
    }
    _cancel.clear();
  }

  /// Deregister completed work immediately. Racing every request against
  /// one long-lived stop future would retain all listeners until logout.
  Future<R> request<R>(Future<R> Function() call) {
    if (!_active) return Future.error(_stopped());
    final result = Completer<R>();
    void cancel() => result.completeError(_stopped());
    _cancel.add(cancel);
    Future<R>.sync(call).then(
      (value) {
        if (_cancel.remove(cancel)) result.complete(value);
      },
      onError: (Object error, StackTrace trace) {
        if (_cancel.remove(cancel)) result.completeError(error, trace);
      },
    );
    return result.future;
  }

  /// A stop or an early wake cancels the real timer. The caller checks
  /// [active] before doing any more work.
  Future<void> pause(Duration delay, {Future<void>? wake}) {
    if (!_active) return Future.value();
    final done = Completer<void>();
    Timer? timer;
    void finish() {
      if (!_cancel.remove(finish)) return;
      timer?.cancel();
      done.complete();
    }

    _cancel.add(finish);
    final wait = _wait;
    if (wait == null) {
      timer = Timer(delay, finish);
    } else {
      Future<void>.sync(() => wait(delay)).then(
        (_) => finish(),
        onError: (Object error, StackTrace trace) {
          if (_cancel.remove(finish)) done.completeError(error, trace);
        },
      );
    }
    wake?.then((_) => finish());
    return done.future;
  }

  /// Only a server-mandated rest excuses the frames queued behind it.
  /// A stuck network request must still count against the route timeout.
  Future<void> rest(Duration delay) async {
    if (!_active) throw _stopped();
    _resting = true;
    try {
      await LimiterWaitProbe.hold(pause(delay));
    } finally {
      _resting = false;
    }
    if (!_active) throw _stopped();
  }

  Future<void> enqueue(Future<void> Function(LimiterWaitProbe? sender) send) {
    if (!_active) throw _stopped();
    if (_queued >= 64) throw StateError('$_label sending is backed up.');
    _queued++;
    final done = Completer<void>();
    final leaveQueue = LimiterWaitProbe.enter(whileTrue: () => _resting);
    final probe = Zone.current[LimiterWaitProbe.zoneKey];
    final sender = probe is LimiterWaitProbe ? probe : null;
    _tail = _tail.then((_) async {
      leaveQueue();
      try {
        if (!_active || sender?.abandoned == true) {
          done.completeError(StateError('$_label: no longer needed.'));
          return;
        }
        await send(sender);
        if (!_active) throw _stopped();
        done.complete();
      } catch (error, trace) {
        done.completeError(error, trace);
      } finally {
        _queued--;
      }
      if (_active && _spacing > Duration.zero) await pause(_spacing);
    });
    return done.future;
  }
}

import 'dart:async';

/// One relay watcher owned by the current runtime. Missing relay addresses
/// and a reduced power budget need no timer. A real cooldown still sets a
/// deadline and transport retry delays are never shortened by a UI event.
final class RelayPollSlot {
  RelayPollSlot(this.index) : assert(index == 0 || index == 1);

  final int index;
  bool _active = true;
  bool get active => _active;

  String? _host;
  String? _route;
  StreamIterator<Object?>? _subscription;
  bool watching(String host) => _host == host;

  Completer<void>? _pending;
  Timer? _timer;
  bool _parked = false;

  /// A host can have several transports, all serving the same mailbox.
  /// Its first available transport determines the earliest time it can
  /// count toward the requested number of distinct hosts.
  Duration? retryIn(DateTime now, Iterable<(String, DateTime?)> routes) {
    final available = <String, DateTime>{};
    for (final (host, until) in routes) {
      final at = until == null || until.isBefore(now) ? now : until;
      final previous = available[host];
      if (previous == null || at.isBefore(previous)) available[host] = at;
    }
    if (available.length <= index) return null;
    DateTime? first;
    DateTime? second;
    for (final at in available.values) {
      if (first == null || at.isBefore(first)) {
        second = first;
        first = at;
      } else if (second == null || at.isBefore(second)) {
        second = at;
      }
    }
    return (index == 0 ? first! : second!).difference(now);
  }

  /// Wake on a route or policy change, or the next eligible address.
  Future<void> park([Duration? retryIn]) => _wait(retryIn, parked: true);

  /// Preserve the transport's mandatory retry delay until shutdown.
  Future<void> backoff(Duration delay) => _wait(delay, parked: false);

  Future<void> _wait(Duration? delay, {required bool parked}) {
    if (!_active) return Future<void>.value();
    assert(_pending == null);
    final pending = _pending = Completer<void>();
    _parked = parked;
    if (delay != null) {
      _timer = Timer(delay, () {
        if (identical(_pending, pending)) _wake();
      });
    }
    return pending.future;
  }

  void _wake() {
    _timer?.cancel();
    _timer = null;
    _parked = false;
    final pending = _pending;
    _pending = null;
    pending?.complete();
  }

  /// A successful operation can clear a cooldown before its timer fires.
  void available() {
    if (_parked) _wake();
  }

  /// The current slot owner chooses a route. A different choice also
  /// retires the old push stream, including its heartbeat, immediately.
  void reconsider(String? Function() currentRoute) {
    if (!_active) return;
    available();
    if (_route != null && _route != currentRoute()) _unsubscribe();
  }

  /// Pull one batch at a time. The producer stays paused while the owner
  /// verifies, saves and acknowledges the previous batch.
  Stream<T> watch<T>(String host, String route, Stream<T> batches) async* {
    if (!_active) return;
    assert(_subscription == null);
    final iterator = StreamIterator<T>(batches);
    _subscription = iterator;
    _host = host;
    _route = route;
    try {
      while (identical(_subscription, iterator) && await iterator.moveNext()) {
        if (!identical(_subscription, iterator)) return;
        yield iterator.current;
      }
    } finally {
      if (identical(_subscription, iterator)) {
        _subscription = null;
        _host = _route = null;
        await iterator.cancel();
      }
    }
  }

  void _unsubscribe() {
    final iterator = _subscription;
    _subscription = null;
    _host = _route = null;
    if (iterator != null) {
      unawaited(iterator.cancel().catchError((Object _) {}));
    }
  }

  void stop() {
    if (!_active) return;
    _active = false;
    _wake();
    _unsubscribe();
  }
}

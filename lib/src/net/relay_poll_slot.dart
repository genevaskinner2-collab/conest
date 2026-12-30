import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../models.dart';
import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _WatchCall = int Function(Pointer<Int64>, int, int);
typedef _WatchNative = Int64 Function(Pointer<Int64>, UintPtr, Uint8);

final class _WatchBuffer implements Finalizable {
  static const capacity = 256;
  static final _release = NativeFinalizer(malloc.nativeFree);
  final Pointer<Int64> rows = malloc<Int64>(capacity * 2);
  final _WatchCall call;

  _WatchBuffer(this.call) {
    _release.attach(this, rows.cast());
  }

  static _WatchBuffer? open() {
    const symbol = 'conest_relay_watch_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      return _WatchBuffer(
        library.lookupFunction<_WatchNative, _WatchCall>(symbol, isLeaf: true),
      );
    }
    return null;
  }
}

final _buffer = _WatchBuffer.open();
bool get nativeRelayWatchAvailable => _buffer != null;

typedef RelayWatchChoice = ({PeerEndpoint? route, Duration? retry});

/// Keep only address ordinals across decisions. Sample every cooldown at
/// one clock tick, including pauses shared by a relay's other transports.
final class RelayWatchPlan {
  RelayWatchPlan(this.source) {
    final groups = <String, int>{};
    for (final route in source) {
      if (route.kind != PeerRouteKind.relay) continue;
      _routes.add(route);
      _hosts.add(groups.putIfAbsent(route.host, () => groups.length));
    }
  }

  final List<PeerEndpoint> source;
  final _routes = <PeerEndpoint>[];
  final _hosts = <int>[];

  RelayWatchChoice select(
    int slot,
    DateTime now,
    DateTime? Function(PeerEndpoint) until,
  ) {
    assert(slot == 0 || slot == 1);
    const parked = (route: null, retry: null);
    if (_routes.length <= slot) return parked;
    final at = now.microsecondsSinceEpoch;
    int delay(int i) {
      final deadline = until(_routes[i])?.microsecondsSinceEpoch;
      return deadline == null || deadline <= at ? 0 : deadline - at;
    }

    final buffer = _buffer;
    if (buffer != null && _routes.length <= _WatchBuffer.capacity) {
      for (var i = 0; i < _routes.length; i++) {
        buffer.rows[i * 2] = _hosts[i];
        buffer.rows[i * 2 + 1] = delay(i);
      }
      final choice = buffer.call(buffer.rows, _routes.length, slot);
      if (choice > _routes.length || choice == -0x8000000000000000) {
        throw StateError('Invalid mailbox watcher selection');
      }
      if (choice == 0) return parked;
      return choice < 0
          ? (route: null, retry: Duration(microseconds: -choice))
          : (route: _routes[choice - 1], retry: Duration.zero);
    }

    // Legacy libraries and oversized address lists.
    final hosts = <int, (int, int)>{};
    for (var i = 0; i < _routes.length; i++) {
      final wait = delay(i);
      final previous = hosts[_hosts[i]];
      if (previous == null || wait < previous.$1) {
        hosts[_hosts[i]] = (wait, i);
      }
    }
    if (hosts.length <= slot) return parked;
    final sorted = hosts.values.toList()
      ..sort((a, b) {
        final order = a.$1.compareTo(b.$1);
        return order != 0 ? order : a.$2.compareTo(b.$2);
      });
    final (wait, position) = sorted[slot];
    return (
      route: wait == 0 ? _routes[position] : null,
      retry: Duration(microseconds: wait),
    );
  }
}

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
  StreamIterator<Object?>? _advancing;
  bool watching(String host) => _host == host;

  Completer<void>? _pending;
  Timer? _timer;
  bool _parked = false;

  String? _pendingFetch;
  bool get receiving =>
      _active && (_subscription != null || _pendingFetch != null);

  /// A long poll has no cancellable stream. Retire its influence on poll
  /// cadence immediately if its route changes while awaiting a response.
  void fetching(String route) {
    if (_active) _pendingFetch = route;
  }

  void fetched() => _pendingFetch = null;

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
    if (_route == null && _pendingFetch == null) return;
    final route = currentRoute();
    if (_pendingFetch != route) _pendingFetch = null;
    if (_route != null && _route != route) _unsubscribe();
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
      while (identical(_subscription, iterator) && await _advance(iterator)) {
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

  Future<bool> _advance(StreamIterator<Object?> iterator) {
    // The first moveNext calls the producer's onListen before the iterator
    // has its subscription. Retire our ownership immediately on a route
    // change, then cancel as soon as the producer hands back that listener.
    _advancing = iterator;
    try {
      return iterator.moveNext();
    } finally {
      _advancing = null;
      if (!identical(_subscription, iterator)) _cancel(iterator);
    }
  }

  void _cancel(StreamIterator<Object?> iterator) {
    unawaited(iterator.cancel().catchError((Object _) {}));
  }

  void _unsubscribe() {
    final iterator = _subscription;
    _subscription = null;
    _host = _route = null;
    if (iterator != null && !identical(_advancing, iterator)) _cancel(iterator);
  }

  void stop() {
    if (!_active) return;
    _active = false;
    _pendingFetch = null;
    _wake();
    _unsubscribe();
  }
}

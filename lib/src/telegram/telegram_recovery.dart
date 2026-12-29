import 'dart:ffi';

import 'td_engine.dart';
import 'telegram_native.dart';

typedef _Native = Uint8 Function(Uint8, Uint8, Uint32);
typedef _Advance = int Function(int, int, int);

/// A single outstanding read. Either the failure or TDLib's recovery
/// event can arrive first. Both events are required to issue one retry.
final class TelegramRecovery {
  static const _pending = 1;
  static const _pendingOffline = 2;
  static const _pendingRestored = 3;
  static const _failed = 4;
  static const _failedOffline = 5;
  static const _retry = 6;
  static const _start = 1;
  static const _startOffline = 2;
  static const _offline = 3;
  static const _ready = 4;
  static const _transientFailure = 5;

  static final _native = _load();
  static bool get native => _native != null;
  static _Advance? _load() {
    const symbol = 'conest_telegram_recovery_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Advance>(symbol, isLeaf: true);
  }

  /// Refusals, malformed responses, flood limits and provider-specific
  /// instructions always leave manual recovery in charge.
  static bool transient(Object error) =>
      error is TdError && const {0, 500, 502, 503, 504}.contains(error.code);

  final _sinceRetry = Stopwatch();
  int _state = 0;

  void start({required bool offline}) {
    _advance(offline ? _startOffline : _start);
  }

  void finish() => _state = 0;
  bool failed() => _advance(_transientFailure);
  bool disconnected() => _advance(_offline);
  bool connected() => _advance(_ready);

  bool _advance(int event) {
    final elapsed = _sinceRetry.isRunning
        ? _sinceRetry.elapsedMilliseconds.clamp(0, 0xffffffff)
        : 0xffffffff;
    final result = (_native ?? _fallback)(_state, event, elapsed);
    if (result == _retry) {
      _state = 0;
      _sinceRetry
        ..reset()
        ..start();
      return true;
    }
    _state = result <= _failedOffline ? result : 0;
    return false;
  }

  static int _fallback(int state, int event, int elapsed) {
    final resume = elapsed >= 30000 ? _retry : _failed;
    return switch ((state, event)) {
      (_, _start) => _pending,
      (_, _startOffline) => _pendingOffline,
      (_pending || _pendingRestored, _offline) => _pendingOffline,
      (_failed, _offline) => _failedOffline,
      (_pendingOffline, _ready) => _pendingRestored,
      (_failedOffline, _ready) => resume,
      (_pendingOffline, _transientFailure) => _failedOffline,
      (_pendingRestored, _transientFailure) => resume,
      (_pending, _transientFailure) => _failed,
      _ => state,
    };
  }
}

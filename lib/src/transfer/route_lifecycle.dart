import 'dart:async';
import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;
import '../transport.dart' show AttachmentRange, TransportSendCancelled;

typedef _RetryNative = Uint32 Function(Uint32, Uint32, Uint32, Uint32, Double);
typedef _RetryDart = int Function(int, int, int, int, double);

/// One timed adapter call. Retire only this call's callbacks, even when
/// the same immutable bytes are already retrying through another route.
final class RangeHandoff {
  RangeHandoff(AttachmentRange source, bool Function() permitted) {
    bool current() => _live && permitted() && _live;
    range = AttachmentRange(
      attachmentId: source.attachmentId,
      offset: source.offset,
      bytes: source.bytes,
      sha256Base64: source.sha256Base64,
      mayRetry: () => current() && (source.mayRetry?.call() ?? true) && _live,
      beforeHandoff: () {
        if (!current()) {
          throw const TransportSendCancelled('Attachment route retired.');
        }
        // The owner retains the final quota and file authorization check.
        source.beforeHandoff?.call();
      },
    );
  }

  bool _live = true;
  late final AttachmentRange range;

  void retire() => _live = false;
}

/// Delays for the receiver's request window, the sender's offer, and each
/// individual route. The transfer owner always decides whether to retry.
abstract final class RouteLifecycle {
  static const _enabled = bool.fromEnvironment(
    'CONEST_ROUTE_LIFECYCLE',
    defaultValue: true,
  );
  static final _native = _enabled ? _load() : null;
  static bool get isNative => _native != null;

  static _RetryDart? _load() {
    const symbol = 'conest_route_retry_ms_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_RetryNative, _RetryDart>(
        symbol,
        isLeaf: true,
      );
      if (call(0, 0, 1 << 20, 4, 0) != 64000 ||
          call(1, 0, 0, 0, 0) != 1000 ||
          call(2, 0, 0, 0, 0) != 5000 ||
          call(3, 0, 0, 0, 0) != 0) {
        throw StateError('Attachment route deadline ABI mismatch.');
      }
      return call;
    }
    return null;
  }

  static const _windows = [30, 30, 60, 120, 300];
  static const _offers = [1, 2, 5, 10, 30, 60, 300];

  /// Allow two windows at the measured rate, with the original 1 Mbit/s
  /// estimate until a sample is available. Bound the timer even for a
  /// positive sample that is too small to represent the estimated delay.
  static Duration window({
    required int attempt,
    required int blockBytes,
    required int window,
    double? bytesPerSecond,
  }) {
    final previous = attempt.clamp(0, _windows.length - 1);
    final rate = bytesPerSecond ?? 0;
    if (blockBytes >= 1 &&
        blockBytes <= 0xffffffff &&
        window >= 1 &&
        window <= 0xffffffff) {
      final value = _native?.call(0, previous, blockBytes, window, rate);
      if (value != null && value >= 30000 && value <= 600000) {
        return Duration(milliseconds: value);
      }
    }
    final speed = rate.isFinite && rate > 0 ? rate : 128 * 1024.0;
    final needed = blockBytes.toDouble() * window * 2 / speed * 1000;
    return Duration(
      milliseconds: needed.clamp(_windows[previous] * 1000, 600000).round(),
    );
  }

  /// Starts with the first failed handoff (zero earlier retries).
  static Duration reconnect(int previous) {
    final n = previous.clamp(0, _offers.length - 1);
    final value = _native?.call(1, n, 0, 0, 0);
    if (value != null && value >= 1000 && value <= 300000) {
      return Duration(milliseconds: value);
    }
    return Duration(seconds: _offers[n]);
  }

  static Duration routeCooldown(int previous) {
    final n = previous.clamp(0, 6);
    final value = _native?.call(2, n, 0, 0, 0);
    if (value != null && value >= 5000 && value <= 300000) {
      return Duration(milliseconds: value);
    }
    return Duration(seconds: (5 << n).clamp(5, 300));
  }
}

/// One short wakeup per active file. Failed requests share the earliest
/// refill, independent of the conservative stall timer. A policy change can
/// withdraw speculative copies without losing a necessary primary retry.
final class BlockWakeups {
  BlockWakeups({
    int Function()? elapsedUs,
    Timer Function(Duration, void Function())? timer,
  }) : _elapsedUs = elapsedUs ?? _clockUs,
       _timer = timer ?? Timer.new;

  static final _clock = Stopwatch()..start();
  static int _clockUs() => _clock.elapsedMicroseconds;
  final int Function() _elapsedUs;
  final Timer Function(Duration, void Function()) _timer;
  Timer? _active;
  bool _firing = false;
  int? _armedAt;
  int? _refillAt;
  int? _hedgeAt;
  void Function()? _refill;
  void Function()? _hedge;

  void requestRefill(void Function() callback, {Duration? wait}) {
    final at =
        _elapsedUs() + (wait ?? RouteLifecycle.routeCooldown(0)).inMicroseconds;
    final existing = _refillAt;
    if (existing != null && existing <= at) return;
    _refillAt = at;
    _refill = callback;
    _arm();
  }

  void scheduleHedge(Duration? wait, void Function() callback) {
    if (wait == null) {
      if (_hedgeAt == null) return;
      _hedge = null;
      _hedgeAt = null;
    } else {
      final at = _elapsedUs() + wait.inMicroseconds;
      final old = _hedgeAt;
      // Repeated window top-ups must not slide an overdue block's 1 s
      // minimum forward, or churn the timer on sub-millisecond clock skew.
      if (old == null ||
          at < old - 1000 ||
          (at > old + 1000 && wait > const Duration(seconds: 1))) {
        _hedgeAt = at;
      }
      _hedge = callback;
    }
    _arm();
  }

  void clear() {
    _active?.cancel();
    _active = null;
    _armedAt = _refillAt = _hedgeAt = null;
    _refill = _hedge = null;
  }

  void _arm() {
    if (_firing) return;
    final refill = _refillAt;
    final hedge = _hedgeAt;
    final next = refill == null || (hedge != null && hedge < refill)
        ? hedge
        : refill;
    if (_armedAt == next) return;
    _active?.cancel();
    _armedAt = next;
    if (next == null) {
      _active = null;
      return;
    }
    final wait = next - _elapsedUs();
    // Round up to the timer's precision. A wake never starts a second
    // timer while a refill is synchronously replacing the request window.
    final delay = Duration(milliseconds: wait <= 0 ? 0 : (wait + 999) ~/ 1000);
    late final Timer timer;
    _active = timer = _timer(delay, () {
      if (!identical(timer, _active)) return;
      _active = null;
      _armedAt = null;
      _firing = true;
      try {
        final now = _elapsedUs();
        if (_refillAt != null && _refillAt! <= now) {
          final callback = _refill!;
          _refillAt = null;
          _refill = null;
          callback();
        }
        // The refill can synchronously close the file or replace the hedge.
        if (_hedgeAt != null && _hedgeAt! <= now) {
          final callback = _hedge!;
          _hedgeAt = null;
          _hedge = null;
          callback();
        }
      } finally {
        _firing = false;
        _arm();
      }
    });
  }
}

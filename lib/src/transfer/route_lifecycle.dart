import 'dart:async';

import '../transport.dart' show AttachmentRange, TransportSendCancelled;
import 'route_timing.dart';

export 'route_timing.dart' show RouteLifecycle, RouteSamples;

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

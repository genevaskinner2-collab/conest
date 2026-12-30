import 'dart:async';

import 'provider_coordinator.dart';

/// One local clock for the scheduler's bounded command window. A timer
/// wakes a stalled adapter, but a delayed timer is never a new grant.
final class ProviderDeadline {
  ProviderDeadline._(this._nowMs, this._opened, this._timeoutMs)
    : _last = _opened;

  final int Function() _nowMs;
  final int _opened;
  final int _timeoutMs;
  int? _last;

  static ProviderDeadline? start({
    required int Function() nowMs,
    required int sealedBytes,
    required int expiresAtMs,
  }) {
    final opened = nowMs();
    if (opened < 0 || opened >= expiresAtMs) return null;
    final window = ProviderCoordinator.plan(
      sealedBytes: sealedBytes,
      remainingMs: expiresAtMs - opened,
    );
    if (window == null) return null;
    return ProviderDeadline._(nowMs, opened, window.timeoutMs);
  }

  int _remaining() {
    final observed = _last;
    if (observed == null) return 0;
    final now = _nowMs();
    final left = ProviderCoordinator.attemptLeft(
      openedMs: _opened,
      observedMs: observed,
      nowMs: now,
      timeoutMs: _timeoutMs,
    );
    _last = left == 0 ? null : now;
    return left;
  }

  bool get current => _remaining() > 0;

  Timer arm(void Function() cancel) =>
      Timer(Duration(milliseconds: _remaining()), cancel);
}

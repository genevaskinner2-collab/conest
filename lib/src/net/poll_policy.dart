import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _Plan = int Function(int, int);
typedef _Retry = int Function(int, int, int);

({_Plan cadence, _Plan timing, _Retry? retry})? _open() {
  const cadence = 'conest_poll_cadence_v1';
  const timing = 'conest_relay_timing_v1';
  const retryName = 'conest_relay_retry_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(cadence) || !library.providesSymbol(timing)) {
      return null;
    }
    final retry = library.providesSymbol(retryName)
        ? library.lookupFunction<Int32 Function(Uint32, Uint32, Int64), _Retry>(
            retryName,
            isLeaf: true,
          )
        : null;
    if (retry != null &&
        (retry(0, 0, 0) != 0x101 ||
            retry(0, 4, 1000000) != 0 ||
            retry(1, 6, 0) != 0x3c06 ||
            retry(2, 4, 0) != 4 ||
            retry(3, 4, 0) != 0 ||
            retry(4, 0, 0) != -1)) {
      throw StateError('Relay retry ABI mismatch');
    }
    return (
      cadence: library.lookupFunction<Int64 Function(Uint32, Uint32), _Plan>(
        cadence,
        isLeaf: true,
      ),
      timing: library.lookupFunction<Int64 Function(Int64, Int64), _Plan>(
        timing,
        isLeaf: true,
      ),
      retry: retry,
    );
  }
  return null;
}

final _core = _open();
bool get nativePollPolicyAvailable => _core != null;
bool get nativeRelayRetryAvailable => _core?.retry != null;

enum PollTraffic { quiet, pushed, relayed }

typedef PollCadence = ({Duration? poll, Duration heartbeat});

PollCadence pollCadence({
  required bool foreground,
  required bool busy,
  required bool android,
  required bool backgroundAllowed,
  required bool cold,
  required bool receiptDue,
  required int factor,
  required PollTraffic traffic,
}) {
  final flags =
      (foreground ? 1 : 0) |
      (busy ? 2 : 0) |
      (android ? 4 : 0) |
      (backgroundAllowed ? 8 : 0) |
      (cold ? 16 : 0) |
      (receiptDue ? 32 : 0) |
      (traffic.index << 6);
  final plan = _core?.cadence(flags, factor);
  if (plan != null && plan >= 0) {
    final poll = plan & 0xffffffff;
    return (
      poll: poll == 0 ? null : Duration(milliseconds: poll),
      heartbeat: Duration(milliseconds: plan >> 32),
    );
  }
  // Existing deployments without runtime scheduling exports.
  final scale = factor.clamp(1, 8);
  final pulse = foreground ? (busy ? 60 : 180) : (android ? 600 : 180) * scale;
  final interval = switch (traffic) {
    _ when cold => null,
    PollTraffic.relayed => const Duration(milliseconds: 250),
    PollTraffic.pushed => const Duration(seconds: 5),
    _ when foreground => Duration(seconds: busy ? 5 : 15),
    _ when android => backgroundAllowed ? Duration(seconds: 30 * scale) : null,
    _ => Duration(seconds: receiptDue ? 5 : 15 * scale),
  };
  return (poll: interval, heartbeat: Duration(seconds: pulse));
}

final class RelayTiming {
  final _estimates = <String, int>{};
  void clear() => _estimates.clear();

  Duration timeout(String key) => Duration(microseconds: _decision(key, -2));
  void elapsed(String key, Duration duration) {
    if (!duration.isNegative) {
      _estimates[key] = _decision(key, duration.inMicroseconds);
    }
  }

  void timedOut(String key) => _estimates[key] = _decision(key, -1);

  int _decision(String key, int sample) {
    final old = _estimates[key] ?? 0;
    final value = _core?.timing(old, sample);
    if (value != null && value > 0) return value;
    if (sample >= 0) {
      return old == 0
          ? (sample == 0 ? 1 : sample)
          : (old + 1) ~/ 2 + (sample + 1) ~/ 2;
    }
    final delay = (3 * old).clamp(4000000, 15000000);
    return sample == -2 || old < delay ? delay : old;
  }
}

/// Wire order for the optional retained-lease and long-poll retry policy.
enum RelayFeedback { empty, slowConsumer, outstandingLease, acknowledged }

({int streak, Duration wait}) relayRetry(
  RelayFeedback feedback,
  int previous, {
  int elapsedUs = 0,
}) {
  assert(previous >= 0 && previous <= 6);
  assert(elapsedUs >= 0 && (feedback == RelayFeedback.empty || elapsedUs == 0));
  final packed = _core?.retry?.call(feedback.index, previous, elapsedUs);
  if (packed != null) {
    if (packed < 0 || (packed & 255) > 6 || (packed >> 8) > 60) {
      throw StateError('Invalid relay retry decision');
    }
    return (streak: packed & 255, wait: Duration(seconds: packed >> 8));
  }
  // Compatibility with deployments that only expose cadence and timing.
  switch (feedback) {
    case RelayFeedback.outstandingLease:
      return (streak: previous, wait: Duration.zero);
    case RelayFeedback.acknowledged:
    case RelayFeedback.empty when elapsedUs >= 1000000:
      return (streak: 0, wait: Duration.zero);
    case RelayFeedback.empty:
      final step = previous.clamp(0, 4);
      return (
        streak: step + 1,
        wait: Duration(seconds: (1 << step).clamp(1, 10)),
      );
    case RelayFeedback.slowConsumer:
      final step = previous.clamp(0, 5);
      return (
        streak: step + 1,
        wait: Duration(seconds: (2 << step).clamp(2, 60)),
      );
  }
}

/// A streak belongs to one selected endpoint. Replacement endpoints must
/// not inherit the previous relay's rapid empty answers.
final class RelayPollBackoff {
  Object? _owner;
  int _streak = 0;

  static Duration waitForCount(int count) =>
      relayRetry(RelayFeedback.empty, count.clamp(1, 5) - 1).wait;

  Duration empty(Object owner, Duration elapsed) {
    final decision = relayRetry(
      RelayFeedback.empty,
      identical(_owner, owner) ? _streak : 0,
      elapsedUs: elapsed.inMicroseconds,
    );
    _owner = decision.streak == 0 ? null : owner;
    _streak = decision.streak;
    return decision.wait;
  }

  void reset() {
    _owner = null;
    _streak = 0;
  }
}

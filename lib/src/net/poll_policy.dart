import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _Plan = int Function(int, int);
({_Plan cadence, _Plan timing})? _open() {
  const cadence = 'conest_poll_cadence_v1';
  const timing = 'conest_relay_timing_v1';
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
    return (
      cadence: library.lookupFunction<Int64 Function(Uint32, Uint32), _Plan>(
        cadence,
        isLeaf: true,
      ),
      timing: library.lookupFunction<Int64 Function(Int64, Int64), _Plan>(
        timing,
        isLeaf: true,
      ),
    );
  }
  return null;
}

final _core = _open();
bool get nativePollPolicyAvailable => _core != null;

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

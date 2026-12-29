import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Deadline = int Function(int, int, int, int, int);
typedef _Route = int Function(int, int, int, int);

({_Deadline deadline, _Route route})? _open() {
  const deadline = 'conest_cold_deadline_v1';
  const route = 'conest_cold_route_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(deadline) || !library.providesSymbol(route)) {
      return null;
    }
    return (
      deadline: library
          .lookupFunction<
            Int64 Function(Int64, Int64, Int64, Int64, Uint32),
            _Deadline
          >(deadline, isLeaf: true),
      route: library
          .lookupFunction<Int64 Function(Uint32, Int64, Int64, Int64), _Route>(
            route,
            isLeaf: true,
          ),
    );
  }
  return null;
}

final _core = _open();
bool get nativeColdPolicyAvailable => _core != null;

const _none = -9223372036854775808;

/// Manual mode has no check deadline, but a pending delivery can still
/// warrant a retry. The ordinary check wins when their deadlines coincide.
int? coldDeadline({
  required DateTime? check,
  required DateTime? retry,
  required DateTime last,
  required Duration spacing,
  required int round,
}) {
  final at = check?.microsecondsSinceEpoch;
  final due = retry?.microsecondsSinceEpoch;
  final start = last.microsecondsSinceEpoch;
  final wait = spacing.isNegative ? 0 : spacing.inMicroseconds;
  final count = round.clamp(0, 5);
  final core = _core;
  if (core != null) {
    final result = core.deadline(at ?? _none, due ?? _none, start, wait, count);
    return result == _none ? null : result;
  }
  // Libraries predating the cold policy still support manual and timed wakes.
  if (due == null) return at;
  final earliest = start + wait * (count == 5 ? 30 : 1 << count);
  final wake = due > earliest ? due : earliest;
  return at == null || wake < at ? wake : at;
}

enum ColdPolicy { idle, alwaysOn, off, exempt }

const coldStart = -1;
const coldStop = -2;
const coldKeep = 0;

/// A positive result arms one delayed recheck in microseconds.
int coldRoute(
  ColdPolicy policy, {
  required bool up,
  required bool held,
  required bool inUse,
  required Duration age,
  required Duration cap,
  required Duration step,
}) {
  final bits = policy.index | (up ? 4 : 0) | (held ? 8 : 0) | (inUse ? 16 : 0);
  final elapsed = age.isNegative ? 0 : age.inMicroseconds;
  final limit = cap.isNegative ? 0 : cap.inMicroseconds;
  final interval = step.isNegative ? 0 : step.inMicroseconds;
  final action = _core?.route(bits, elapsed, limit, interval);
  if (action != null && action >= coldStop) return action;
  if (policy == ColdPolicy.exempt) return coldKeep;
  if (policy == ColdPolicy.off) return up ? coldStop : coldKeep;
  if (policy == ColdPolicy.alwaysOn || held) return up ? coldKeep : coldStart;
  if (!up) return coldKeep;
  if (!inUse || elapsed >= limit || interval == 0) return coldStop;
  return interval < limit - elapsed ? interval : limit - elapsed;
}

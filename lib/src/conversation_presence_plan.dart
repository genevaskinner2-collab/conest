import 'dart:ffi';
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _ClockNative = Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Clock = int Function(int, int, int, int, int, int);
typedef _UpdateNative = Int32 Function(Uint8, Int64, Int64);
typedef _RouteNative = Int32 Function(Int64, Int64, Int64);
typedef _Triple = int Function(int, int, int);
typedef _LinkNative = Int32 Function(Uint8, Int64, Int64, Int64);
typedef _Link = int Function(int, int, int, int);
typedef _Calls = ({
  _Clock offset,
  _Triple update,
  _Triple route,
  _Link link,
  _Triple report,
});
final _calls = _load();
bool get nativePresenceAvailable => _calls != null;

_Calls? _load() {
  const clock = 'conest_contact_clock_v1';
  const update = 'conest_contact_cold_update_v1';
  const route = 'conest_contact_cold_route_v1';
  const link = 'conest_contact_link_status_v1';
  const report = 'conest_contact_link_report_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (![clock, update, route, link, report].every(library.providesSymbol)) {
      return null;
    }
    final calls = (
      offset: library.lookupFunction<_ClockNative, _Clock>(clock, isLeaf: true),
      update: library.lookupFunction<_UpdateNative, _Triple>(
        update,
        isLeaf: true,
      ),
      route: library.lookupFunction<_RouteNative, _Triple>(route, isLeaf: true),
      link: library.lookupFunction<_LinkNative, _Link>(link, isLeaf: true),
      report: library.lookupFunction<_UpdateNative, _Triple>(
        report,
        isLeaf: true,
      ),
    );
    if (calls.offset(0, 0, 0, 60000000, 80000000, 61000000) != 60000000 ||
        calls.offset(86400000001, 0, 0, 60000000, 80000000, 61000000) != 0 ||
        calls.update(1, -1, 5) != 0 ||
        calls.update(1, 0, 1440) != 1 ||
        calls.update(0, 0, -1) != 2 ||
        calls.route(172800000001, 0, 1) != -1 ||
        calls.route(0, 0, 5) != 5 ||
        calls.route(0, 1, 7) != 0 ||
        calls.link(7, 100, 100, 99) != 1 ||
        calls.link(7, 100, 100, 100) != 0 ||
        calls.link(5, 100, 0, 99) != 2 ||
        calls.report(1, 604800000000, 0) != 0 ||
        calls.report(1, 1, 0) != 3 ||
        calls.report(7, 1, 1) != 1) {
      throw StateError('Contact presence ABI mismatch.');
    }
    return calls;
  }
  return null;
}

enum LinkObservation { twoWay, inboundOnly, failing, unknown }

LinkObservation observedLink({
  required int? success,
  required int? signal,
  required int? failure,
}) {
  final native = _calls;
  if (native != null) {
    final flags =
        (success != null ? 1 : 0) |
        (signal != null ? 2 : 0) |
        (failure != null ? 4 : 0);
    return LinkObservation.values[native.link(
      flags,
      success ?? 0,
      signal ?? 0,
      failure ?? 0,
    )];
  }
  const window = 30 * Duration.microsecondsPerMinute;
  final incoming = signal != null && signal < window;
  if (failure != null &&
      failure < window &&
      (success == null || failure < success)) {
    return incoming ? LinkObservation.inboundOnly : LinkObservation.failing;
  }
  if (success != null && success < window) return LinkObservation.twoWay;
  return incoming ? LinkObservation.inboundOnly : LinkObservation.unknown;
}

bool reportFresh(int age) {
  final native = _calls;
  return native != null
      ? native.report(0, age, 0) & 1 != 0
      : age >= 0 && age < 7 * Duration.microsecondsPerDay;
}

bool reportAccepted({
  required bool known,
  required int age,
  required int? prior,
  required bool same,
}) {
  final native = _calls;
  if (native != null) {
    final flags = (known ? 1 : 0) | (prior == null ? 0 : 2) | (same ? 4 : 0);
    return native.report(flags, age, prior ?? 0) & 2 != 0;
  }
  return known &&
      reportFresh(age) &&
      (prior == null || age < prior || age == prior && !same);
}

typedef _Sample = ({int at, int gap});
typedef _Cold = ({int at, int sent, int minutes, Set<String> awake});

final class PeerAvailability {
  final _samples = <String, List<_Sample>>{};
  final _cold = <String, _Cold>{};
  final _withdrawn = <String, int>{};
  final _until = <String, int>{};
  static const _coldLimit = 512;
  static const _clockLimit = 4096;

  void clear() {
    _samples.clear();
    _cold.clear();
    _withdrawn.clear();
    _until.clear();
  }

  void retire(String id) {
    _samples.remove(id);
    _cold.remove(id);
    _withdrawn.remove(id);
    _until.remove(id);
  }

  /// The minimum of the three most recent consistent live samples. Read
  /// time also counts, even when this contact never sends another sample.
  void observeClock(String id, DateTime now, DateTime sentAt) {
    final samples = _samples.remove(id) ?? <_Sample>[];
    if (_samples.length >= _clockLimit) _samples.remove(_samples.keys.first);
    if (samples.length == 3) samples.removeAt(0);
    final at = now.microsecondsSinceEpoch;
    samples.add((at: at, gap: at - sentAt.microsecondsSinceEpoch));
    _samples[id] = samples;
  }

  Duration? offset(String id, DateTime now) {
    final samples = _samples[id];
    if (samples == null || samples.length < 3) return null;
    final at = now.microsecondsSinceEpoch;
    final a = samples[0], b = samples[1], c = samples[2];
    final native = _calls;
    if (native != null) {
      final value = native.offset(
        at - a.at,
        at - b.at,
        at - c.at,
        a.gap,
        b.gap,
        c.gap,
      );
      return value == 0 ? null : Duration(microseconds: value);
    }
    for (final sample in samples) {
      final age = at - sample.at;
      if (age < 0 || age > Duration.microsecondsPerDay) return null;
    }
    final gaps = [a.gap, b.gap, c.gap]..sort();
    if (gaps.last - gaps.first > 30 * Duration.microsecondsPerSecond ||
        gaps.first.abs() < Duration.microsecondsPerMinute) {
      return null;
    }
    return Duration(microseconds: gaps.first);
  }

  void observeCold(
    String id,
    Object? told,
    Object? awake,
    DateTime sentAt,
    DateTime now,
  ) {
    final previous = _cold[id]?.sent ?? _withdrawn[id];
    final sent = sentAt.microsecondsSinceEpoch;
    final delta = previous == null ? 0 : sent - previous;
    final minutes = told is int ? told : -1;
    final action =
        _calls?.update(previous == null ? 0 : 1, delta, minutes) ??
        (delta < 0
            ? 0
            : minutes >= 0 && minutes <= 1440
            ? 1
            : 2);
    if (action == 0) return;
    _withdrawn.remove(id);
    if (action == 1) {
      if (_cold.length >= _coldLimit && !_cold.containsKey(id)) {
        final oldest = _cold.keys.first;
        _cold.remove(oldest);
        _until.remove(oldest);
      }
      _cold[id] = (
        minutes: minutes,
        awake: Set.unmodifiable({
          if (awake is List)
            for (final name in awake.take(16))
              if (name is String && name.length <= 24) name,
        }),
        sent: sent,
        at: now.microsecondsSinceEpoch,
      );
    } else {
      _cold.remove(id);
      _until.remove(id);
      if (_withdrawn.length >= _coldLimit) {
        _withdrawn.remove(_withdrawn.keys.first);
      }
      _withdrawn[id] = sent;
    }
  }

  int _state(String id, DateTime now) {
    final known = _cold[id];
    if (known == null) return -1;
    final at = now.microsecondsSinceEpoch;
    final age = at - known.at;
    final remaining = (_until[id] ?? at) - at;
    final minutes = known.minutes;
    final state =
        _calls?.route(age, remaining, minutes) ??
        (age < 0 || age > 2 * Duration.microsecondsPerDay
            ? -1
            : remaining > 0
            ? 0
            : minutes == 0
            ? 60
            : minutes.clamp(1, 60));
    if (state < 0) {
      _cold.remove(id);
      _until.remove(id);
    }
    return state;
  }

  Set<String> awakeNames(String id) => _cold[id]?.awake ?? const {};
  bool cold(String id, DateTime now) => _state(id, now) >= 0;
  bool skipDirect(String id, DateTime now) => _state(id, now) == 0;
  void asleep(String id, DateTime now) {
    final wait = _state(id, now);
    if (wait > 0) {
      _until[id] =
          now.microsecondsSinceEpoch + wait * Duration.microsecondsPerMinute;
    }
  }
}

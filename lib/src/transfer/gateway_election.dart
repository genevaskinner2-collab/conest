import 'dart:convert';
import 'dart:ffi';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

import '../native_library.dart' show conestNativeLibraryCandidates;

/// How well one own device reaches a target (a contact, a group, a radio
/// node), as that device itself reports it to the account's other devices.
class RouteScore {
  const RouteScore({
    this.heardAgo,
    this.direct = false,
    this.rttMs,
    this.mains = false,
    this.desktop = false,
    this.metered = false,
  });

  /// How long ago the target was last heard from through this device;
  /// null when never (or not lately).
  final Duration? heardAgo;

  /// A direct path (LAN, or direct Iroh) is open now.
  final bool direct;
  final double? rttMs;
  final bool mains;
  final bool desktop;
  final bool metered;

  /// Heard from lately enough to count as in reach.
  static const Duration reachWindow = Duration(minutes: 15);

  bool get inReach =>
      heardAgo != null && !heardAgo!.isNegative && heardAgo! <= reachWindow;

  /// A wall-clock correction must not promote a future observation to
  /// evidence of an open path. The two signals have independent ages.
  factory RouteScore.local(DateTime now, DateTime? heard, DateTime? twoWay) =>
      RouteScore(
        heardAgo: heard == null || heard.isAfter(now)
            ? null
            : now.difference(heard),
        direct:
            twoWay != null &&
            !twoWay.isAfter(now) &&
            now.difference(twoWay) < const Duration(minutes: 2),
      );

  Map<String, Object> toJson() => {
    if (heardAgo != null && !heardAgo!.isNegative) 'heard': heardAgo!.inSeconds,
    if (direct) 'direct': true,
    if (rttMs != null) 'rtt': rttMs!.round(),
    if (mains) 'mains': true,
    if (desktop) 'desktop': true,
    if (metered) 'metered': true,
  };

  /// Reads a score from another device: bounded, and a lie can only make
  /// that device look better or worse for itself.
  static RouteScore fromJson(Object? json) {
    if (json is! Map) return const RouteScore();
    int? seconds(Object? v) =>
        v is int && v >= 0 && v < 30 * 24 * 3600 ? v : null;
    final heard = seconds(json['heard']);
    final rtt = json['rtt'];
    return RouteScore(
      heardAgo: heard == null ? null : Duration(seconds: heard),
      direct: json['direct'] == true,
      rttMs: rtt is int && rtt >= 0 && rtt < 600000 ? rtt.toDouble() : null,
      mains: json['mains'] == true,
      desktop: json['desktop'] == true,
      metered: json['metered'] == true,
    );
  }
}

/// The own devices best placed to handle [target], best first: those in
/// reach before those not, then a direct path, a quicker one, mains power,
/// a desktop, an unmetered network, and last a hash of the target and the
/// device (so the tie breaks the same on every device, and differently
/// for different targets, spreading the load).
List<String> rankGateways(String target, Map<String, RouteScore> scores) {
  return _plan(target, scores, null).ranked;
}

/// The gateway for [target]: the best ranked, but [current] stays while it
/// is still in reach and no better placed device is *more than* a step
/// ahead (a device in reach never gives way to one that is not; between
/// two in reach, the one on a direct path is not displaced by a mere
/// tie-break), so the choice does not flap.
String? electGateway(
  String target,
  Map<String, RouteScore> scores, {
  String? current,
}) {
  return _plan(target, scores, current).elected;
}

typedef _Native = Int32 Function(Pointer<Uint64>, UintPtr, Int32);
typedef _Rank = int Function(Pointer<Uint64>, int, int);
typedef _Score = ({int flags, double rtt});

final _Rank? _rank = _load();
bool get gatewayRankingNative => _rank != null;

_Rank? _load() {
  const name = 'conest_mesh_gateway_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final rank = library.lookupFunction<_Native, _Rank>(name);
    final words = calloc<Uint64>(6);
    try {
      words[0] = 3 | (0xffffffff << 32);
      words[4] = 3;
      if (rank(words, 3, 0) != 0 ||
          words[0] != 2 ||
          words[1] != 0 ||
          words[2] != 1) {
        throw StateError('Gateway ranking ABI mismatch');
      }
    } finally {
      calloc.free(words);
    }
    return rank;
  }
  return null;
}

_Score _score(RouteScore score) => (
  flags:
      (score.inReach ? 1 : 0) |
      (score.direct ? 2 : 0) |
      (score.mains ? 4 : 0) |
      (score.desktop ? 8 : 0) |
      (score.metered ? 16 : 0),
  rtt: score.rttMs ?? 1e9,
);

({List<String> ranked, String? elected}) _plan(
  String target,
  Map<String, RouteScore> scores,
  String? current,
) {
  if (scores.length <= 1) {
    return (ranked: scores.keys.toList(), elected: scores.keys.firstOrNull);
  }
  final rows = <String, _Score>{};
  for (final MapEntry(key: id, value: score) in scores.entries) {
    final prior = rows[id];
    final next = _score(score);
    // Identity maps may carry two strings naming one signed device.
    // Count it once, retaining only benefits both reports agree on.
    rows[id] = prior == null
        ? next
        : (
            flags:
                (prior.flags & next.flags) | ((prior.flags | next.flags) & 16),
            rtt: prior.rtt.compareTo(next.rtt) > 0 ? prior.rtt : next.rtt,
          );
  }
  final ids = rows.keys.toList()..sort();
  final n = ids.length;
  final facts = [for (final id in ids) rows[id]!];
  final ties = List<int>.filled(n, -1);
  int tie(int index) {
    if (ties[index] >= 0) return ties[index];
    final bytes = sha256.convert(utf8.encode('$target|${ids[index]}')).bytes;
    return ties[index] =
        bytes[0] << 24 | bytes[1] << 16 | bytes[2] << 8 | bytes[3];
  }

  final held = current == null ? -1 : ids.indexOf(current);
  final rank = n > 16 ? null : _rank;
  if (rank == null) {
    // Older binaries retain the established score and lexical tie order.
    final order = List.generate(n, (i) => i)
      ..sort((a, b) {
        final x = facts[a], y = facts[b];
        int prefer(int bit) => (y.flags & bit).compareTo(x.flags & bit);
        var diff = prefer(1);
        if (diff == 0) diff = prefer(2);
        if (diff == 0) diff = x.rtt.compareTo(y.rtt);
        if (diff == 0) diff = prefer(4);
        if (diff == 0) diff = prefer(8);
        if (diff == 0) diff = -prefer(16);
        if (diff == 0) diff = tie(a).compareTo(tie(b));
        return diff == 0 ? a.compareTo(b) : diff;
      });
    final first = order.first;
    final top = facts[first].flags;
    final keep =
        held >= 0 &&
        (top & 1 == 0 ||
            (facts[held].flags & 1 != 0 &&
                (top & 2 == 0 || facts[held].flags & 2 != 0)));
    return (
      ranked: [for (final i in order) ids[i]],
      elected: ids[keep ? held : first],
    );
  }

  // Compute a tie once per tied device, never per comparison. Lexical
  // ordinals let Rust break a 32-bit tie without receiving any identifiers.
  final seen = <(int, double?), int>{};
  for (final (i, row) in facts.indexed) {
    final key = (row.flags, row.rtt.isNaN ? null : row.rtt);
    final other = seen[key];
    if (other == null) {
      seen[key] = i;
    } else {
      tie(other);
      tie(i);
    }
  }
  final words = calloc<Uint64>(n * 2);
  try {
    final doubles = words.cast<Double>();
    for (final (i, row) in facts.indexed) {
      words[2 * i] = row.flags | ((ties[i] < 0 ? 0 : ties[i]) << 32);
      doubles[2 * i + 1] = row.rtt;
    }
    final chosen = rank(words, n, held);
    if (chosen < 0 || chosen >= n) {
      throw StateError('Invalid gateway election');
    }
    final ranked = <String>[];
    var remaining = (1 << n) - 1;
    for (var i = 0; i < n; i++) {
      final index = words[i];
      if (index < 0 || index >= n || remaining & (1 << index) == 0) {
        throw StateError('Invalid gateway order');
      }
      remaining &= ~(1 << index);
      ranked.add(ids[index]);
    }
    return (ranked: ranked, elected: ids[chosen]);
  } finally {
    calloc.free(words);
  }
}

/// How long [deviceId] waits before passing on a message from [target], by
/// its place in [ranked]: the first at once, each next [step] later, to
/// [cap]. A device that is not ranked waits the longest.
Duration passOnDelay(
  String deviceId,
  List<String> ranked, {
  Duration step = const Duration(seconds: 2),
  Duration cap = const Duration(seconds: 15),
}) {
  final unique = ranked.toSet();
  var place = 0;
  for (final id in unique) {
    if (id == deviceId) break;
    place++;
  }
  final delay = step * place;
  return delay > cap ? cap : delay;
}

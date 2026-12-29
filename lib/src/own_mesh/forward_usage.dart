import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'mesh_owner.dart';

/// In-memory frame budget, scoped to the current profile. Keep ordinary
/// UTC minute boundaries without granting extra frames after a date change.
/// There are no timers or background wakeups while the profile is idle.
final class ForwardIngress {
  ForwardIngress({int Function()? elapsedMicros})
    : _elapsedMicros = elapsedMicros ?? _clock();

  static int Function() _clock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMicroseconds;
  }

  final int Function() _elapsedMicros;
  final _byEndpoint = <String, int>{};
  int? _origin;
  int? _phase;
  int _minute = 0;
  int _total = 0;

  bool take(String endpoint, DateTime now) {
    final tick = _elapsedMicros();
    if (tick < 0) return false;
    final window = MeshOwner.ingressWindow(
      origin: _origin ??= tick,
      tick: tick,
      phase: _phase ??=
          now.microsecondsSinceEpoch % Duration.microsecondsPerMinute,
      prior: _minute,
      total: _total,
      endpoint: _byEndpoint[endpoint] ?? 0,
    );
    if (window == null) return false;
    if (window != _minute) {
      _minute = window;
      _total = 0;
      _byEndpoint.clear();
    }
    _total++;
    _byEndpoint[endpoint] = (_byEndpoint[endpoint] ?? 0) + 1;
    return true;
  }
}

/// Immutable per-sender usage in the same encrypted snapshot as the queue.
/// A missing field denotes a pre-ledger profile. A present but invalid
/// field cannot silently recover another allowance on save or rollover.
final class ForwardUsage {
  const ForwardUsage._(this.day, this._rows);
  const ForwardUsage._blocked() : day = -1, _rows = const {};

  static const _limit = 4096;
  static final _digest = RegExp(r'^[0-9a-f]{64}$');
  final int day;
  final Map<String, (int, int)> _rows;

  bool get blocked => day < 0;
  static int dayOf(DateTime now) =>
      now.toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

  static String _key(String sender) =>
      sha256.convert(utf8.encode('forward-usage-v1|$sender')).toString();

  (int, int)? usageOf(String sender) => _rows[_key(sender)];

  static ForwardUsage? reserve({
    required ForwardUsage? previous,
    required String sender,
    required DateTime at,
    required int size,
    required int senderPending,
    required int totalPending,
  }) {
    if (sender.isEmpty || sender.length > 160 || previous?.blocked == true) {
      return null;
    }
    final key = _key(sender);
    final day = dayOf(at);
    final prior = previous?._rows[key];
    final next = MeshOwner.forward(
      priorDay: previous?.day ?? day,
      day: day,
      count: prior?.$1 ?? 0,
      bytes: prior?.$2 ?? 0,
      size: size,
      senderPending: senderPending,
      totalPending: totalPending,
    );
    if (next == null ||
        (prior == null &&
            !next.rollover &&
            (previous?._rows.length ?? 0) >= _limit)) {
      return null;
    }
    return ForwardUsage._(day, {
      if (!next.rollover) ...?previous?._rows,
      key: (next.count, next.bytes),
    });
  }

  /// Legacy vaults retain only the pending portion of past traffic.
  /// Recover those charges once, before a successful retry removes them.
  static ForwardUsage? migrate(
    Iterable<({String sender, DateTime at, int size})> pending,
  ) {
    final rows = <String, (int, int)>{};
    var day = -1;
    var count = 0;
    for (final request in pending) {
      if (++count > 500 ||
          request.sender.isEmpty ||
          request.sender.length > 160 ||
          request.size <= 0) {
        return const ForwardUsage._blocked();
      }
      final at = dayOf(request.at);
      if (at < day) continue;
      if (at > day) {
        rows.clear();
        day = at;
      }
      final key = _key(request.sender);
      final previous = rows[key] ?? (0, 0);
      final bytes =
          previous.$2 + request.size.clamp(1, MeshOwner.maxEnvelopeBytes);
      rows[key] = (previous.$1 + 1, bytes.clamp(1, MeshOwner.maxForwardBytes));
    }
    return rows.isEmpty ? null : ForwardUsage._(day, rows);
  }

  Object toJson() => blocked
      ? false
      : [
          day,
          for (final row in _rows.entries)
            [row.key, row.value.$1, row.value.$2],
        ];

  factory ForwardUsage.fromJson(Object? source) {
    const invalid = ForwardUsage._blocked();
    if (source is! List || source.length < 2 || source.length > _limit + 1) {
      return invalid;
    }
    final day = source.first;
    if (day is! int || day < 0 || day > 100000000) return invalid;
    final rows = <String, (int, int)>{};
    for (final row in source.skip(1)) {
      if (row is! List || row.length != 3) return invalid;
      final key = row[0];
      final count = row[1];
      final bytes = row[2];
      if (key is! String ||
          key.length != 64 ||
          !_digest.hasMatch(key) ||
          rows.containsKey(key) ||
          count is! int ||
          count < 1 ||
          count > MeshOwner.maxForwardCount ||
          bytes is! int ||
          bytes < count ||
          bytes > MeshOwner.maxForwardBytes ||
          bytes > count * MeshOwner.maxEnvelopeBytes) {
        return invalid;
      }
      rows[key] = (count, bytes);
    }
    return ForwardUsage._(day, rows);
  }
}

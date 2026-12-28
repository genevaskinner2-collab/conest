import 'dart:ffi';
import 'dart:math';

import '../native_library.dart';

typedef _Native = Int64 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int, int, int);

_Plan? _load() {
  const name = 'conest_history_service_v1';
  for (final candidate in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(candidate);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final plan = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (plan(0, 0, 299, 300, 32) != ((3600 << 8) | 1) ||
        plan(3600000000, 0, 12, 300, 1) != -2) {
      throw StateError('History service ABI mismatch');
    }
    return plan;
  }
  return null;
}

/// One offer per authenticated request, including requests for several chats.
/// Timers that have no capacity consume nothing. A charged slot never returns
/// to the caller on cancellation, replay or a failed write.
final class HistoryOffer {
  HistoryOffer._(
    this._meter,
    this._peer,
    this._at,
    this._rows,
    this._remaining,
    this.retrySeconds,
  );
  final HistoryService _meter;
  final String _peer;
  final int _at;
  final List<int> _rows;
  int _remaining;
  final int retrySeconds;

  bool get available =>
      !_meter._closed &&
      _remaining > 0 &&
      identical(_meter._rows[_peer], _rows) &&
      _meter._turns[_peer] == this;

  bool take() {
    if (!available) return false;
    _remaining--;
    _rows.add(_rows.isEmpty ? _at : max(_rows.last, _at));
    _meter._changed();
    return true;
  }
}

/// Sliding service limits are independent of byte allowances and UTC midnight.
/// Keep the compact debit journal inside the single encrypted snapshot. A
/// malformed journal cannot silently reload a fresh allowance.
final class HistoryService {
  HistoryService(this.owner, Object? record) {
    if (record == null) return;
    if (record is! List ||
        record.length != 3 ||
        record[0] != 1 ||
        record[1] != owner ||
        record[2] is! Map ||
        (record[2] as Map).length > _maxPeers) {
      _closed = true;
      return;
    }
    for (final entry in (record[2] as Map).entries) {
      final peer = entry.key;
      final raw = entry.value;
      if (peer is! String ||
          peer.isEmpty ||
          peer.length > 170 ||
          raw is! List ||
          raw.length > 300) {
        _closed = true;
        return;
      }
      final row = <int>[];
      for (final at in raw) {
        if (at is! int ||
            at < 0 ||
            at > 8640000000000000000 ||
            (row.isNotEmpty && row.last > at)) {
          _closed = true;
          return;
        }
        row.add(at);
      }
      _rows[peer] = row;
    }
  }

  static final _Plan? _native = _load();
  static bool get isNative => _native != null;
  static const _maxPeers = 32;
  final String owner;
  final _rows = <String, List<int>>{};
  final _turns = <String, HistoryOffer>{};
  bool _closed = false;
  int _version = 0;
  int _durable = 0;
  List<Object>? _record;
  Future<bool>? _saving;

  int count(String peer) => _rows[peer]?.length ?? 0;
  bool get dirty => !_closed && _durable < _version;
  int get version => _version;
  void close() => _closed = true;

  void _changed() {
    _record = null;
    _version++;
  }

  List<Object>? get snapshot {
    if (_closed || _version == 0) return null;
    return _record ??= [
      1,
      owner,
      {
        for (final entry in _rows.entries)
          if (entry.value.isNotEmpty) entry.key: List<int>.of(entry.value),
      },
    ];
  }

  void saved(int revision) {
    if (!_closed && revision <= _version) _durable = max(_durable, revision);
  }

  // A concurrent quota or content write may already cover this batch.
  // Never wait for pages arriving after the current handoff.
  Future<bool> ensure(Future<void> Function() save) async {
    final revision = _version;
    while (!_closed && _durable < revision) {
      final write = _saving ??= _save(save);
      final ok = await write;
      if (identical(write, _saving)) _saving = null;
      if (!ok) return false;
    }
    return !_closed;
  }

  Future<bool> _save(Future<void> Function() save) async {
    final revision = _version;
    try {
      await save();
    } catch (_) {
      return false;
    }
    return !_closed && _durable >= revision;
  }

  HistoryOffer? offer(String peer, DateTime now, int limit, int request) {
    final at = now.microsecondsSinceEpoch;
    if (_closed ||
        at < 0 ||
        peer.isEmpty ||
        peer.length > 170 ||
        limit < 0 ||
        limit > 300 ||
        request < 1 ||
        request > 32) {
      return null;
    }
    final plan = _native ?? _compat;
    if (!_rows.containsKey(peer) && _rows.length >= _maxPeers) {
      _rows.removeWhere((key, row) {
        if (row.isNotEmpty && plan(at, row.last, row.length, limit, 1) >= -1) {
          return false;
        }
        _turns.remove(key);
        return true;
      });
      if (_rows.length >= _maxPeers) return null;
      _changed();
    }
    final row = _rows.putIfAbsent(peer, () => []);
    int check() => plan(at, row.firstOrNull ?? 0, row.length, limit, request);
    var result = check();
    if (result <= -2) {
      final through = -result - 2;
      final retained = row.indexWhere((stamp) => stamp > through);
      row.removeRange(0, retained == -1 ? row.length : retained);
      _changed();
      result = check();
    }
    final admitted = result & 255;
    final wait = result >> 8;
    if (admitted > request ||
        admitted > max(0, limit - row.length) ||
        wait < 10 ||
        wait > 3600) {
      throw StateError('Invalid history service decision');
    }
    return _turns[peer] = HistoryOffer._(this, peer, at, row, admitted, wait);
  }

  // Compatibility with deployments that predate the service endpoint.
  static int _compat(int now, int first, int used, int limit, int count) {
    const hour = Duration.microsecondsPerHour;
    final age = max(0, now - first);
    if (used != 0 && age >= hour) return -(now - hour) - 2;
    final pages = min(count, max(0, limit - used));
    final wait = used == 0
        ? (pages == 0 ? 60 : 3600)
        : max(10, (hour - age + 999999) ~/ 1000000);
    return (wait << 8) | pages;
  }
}

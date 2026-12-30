import 'dart:async';
import 'dart:ffi';
import 'dart:math';

import '../native_library.dart';
import 'accounting.dart' show NativeAccounting;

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
    this._expired,
    this._remaining,
    this.retrySeconds,
  );
  final HistoryService _meter;
  final String _peer;
  final int _at;
  final List<int> _rows;
  int _expired;
  int _remaining;
  final int retrySeconds;

  bool get available =>
      !_meter._closed &&
      _remaining > 0 &&
      identical(_meter._turns[_peer], this);

  bool take() {
    if (!available) return false;
    if (!_meter._claim(_peer, _rows, _at)) return false;
    if (_expired > 0) {
      _rows.removeRange(0, _expired);
      _expired = 0;
    }
    if (--_remaining == 0) _meter._turns.remove(_peer);
    _rows.add(_rows.isEmpty ? _at : max(_rows.last, _at));
    _meter._changed();
    return true;
  }
}

/// Sliding service limits are independent of byte allowances and UTC midnight.
/// Keep the compact debit journal inside the single encrypted snapshot. A
/// malformed journal cannot silently reload a fresh allowance.
final class HistoryService {
  HistoryService(
    this.owner,
    Object? record, {
    void Function(List<Object>)? captured,
  }) : _captured = captured {
    if (record == null) return;
    if (record is! List ||
        record.length != 3 ||
        record[0] is! int ||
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

  /// Each charged timestamp is a debit. Keep the larger multiplicity from
  /// either image, including distinct pages charged in the same microsecond.
  static Object? reconcile(String owner, Object? snapshot, Object? checkpoint) {
    final a = HistoryService(owner, snapshot);
    final b = HistoryService(owner, checkpoint);
    if (a._closed || b._closed) return false;
    if (snapshot == null) return checkpoint;
    if (checkpoint == null) return snapshot;
    if (NativeAccounting.available) {
      List<int> encode(HistoryService record) => [
        record._rows.length,
        for (final entry in record._rows.entries) ...[
          entry.key.length,
          ...entry.key.codeUnits,
          entry.value.length,
          ...entry.value,
        ],
      ];
      final merged = NativeAccounting.reconcile(1, encode(a), encode(b));
      if (merged.isEmpty) return false;
      final rows = <String, List<int>>{};
      var i = 1;
      for (var n = 0; n < merged[0]; n++) {
        final units = merged[i++];
        final peer = String.fromCharCodes(merged.sublist(i, i + units));
        i += units;
        final count = merged[i++];
        rows[peer] = merged.sublist(i, i + count);
        i += count;
      }
      return [1, owner, rows];
    }
    final peers = {...a._rows.keys, ...b._rows.keys};
    if (peers.length > _maxPeers) return false;
    final rows = <String, List<int>>{};
    for (final peer in peers) {
      final left = a._rows[peer] ?? const <int>[];
      final right = b._rows[peer] ?? const <int>[];
      final row = <int>[];
      var i = 0;
      var j = 0;
      while (i < left.length || j < right.length) {
        final at = i == left.length
            ? right[j]
            : j == right.length
            ? left[i]
            : min(left[i], right[j]);
        var x = 0;
        var y = 0;
        while (i < left.length && left[i] == at) {
          i++;
          x++;
        }
        while (j < right.length && right[j] == at) {
          j++;
          y++;
        }
        for (var n = 0; n < max(x, y); n++) {
          row.add(at);
        }
        if (row.length > 300) return false;
      }
      rows[peer] = row;
    }
    return [1, owner, rows];
  }

  static final _Plan? _native = _load();
  static bool get isNative => _native != null;
  static const _maxPeers = 32;
  final String owner;
  final void Function(List<Object>)? _captured;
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
    // VaultSnapshot shares the exact revision with queued writes.
    if (_record != null) return _record;
    final result = _record = List<Object>.unmodifiable([
      1,
      owner,
      Map<String, List<int>>.unmodifiable({
        for (final entry in _rows.entries)
          if (entry.value.isNotEmpty)
            entry.key: List<int>.unmodifiable(entry.value),
      }),
    ]);
    _captured?.call(result);
    return result;
  }

  void saved(int revision) {
    if (!_closed && revision <= _version) _durable = max(_durable, revision);
  }

  // A concurrent quota or content write may already cover this batch.
  // Never wait for pages arriving after the current handoff.
  Future<bool> ensure(Future<void> Function() save) async {
    final revision = _version;
    while (!_closed && _durable < revision) {
      // Vault capture may synchronously request another reservation.
      // Publish the in-flight write before any application code runs.
      var write = _saving;
      if (write == null) {
        final started = Completer<bool>();
        write = _saving = started.future;
        started.complete(_save(save));
      }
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

  // A full ledger needs just one free slot. Only the newest debit in
  // a row can prove that the entire row has aged out.
  String? _expiredPeer(int at) {
    final plan = _native ?? _compat;
    for (final entry in _rows.entries) {
      final row = entry.value;
      if (row.isEmpty || plan(at, row.last, row.length, 1, 1) <= -2) {
        return entry.key;
      }
    }
    return null;
  }

  bool _claim(String peer, List<int> row, int at) {
    final prior = _rows[peer];
    if (prior != null) return identical(row, prior);
    if (_rows.length >= _maxPeers) {
      // The slot observed at offer time may since have been renewed.
      final expired = _expiredPeer(at);
      if (expired == null) return false;
      _turns.remove(expired);
      _rows.remove(expired);
    }
    _rows[peer] = row;
    return true;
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
    final prior = _rows[peer];
    if (prior == null &&
        _rows.length >= _maxPeers &&
        _expiredPeer(at) == null) {
      return null;
    }
    // A capacity check, disabled chat or corrected clock can abandon an
    // offer. Compute expiry without mutating any durable debit until take.
    final row = prior ?? <int>[];
    var expired = 0;
    var result = plan(at, row.firstOrNull ?? 0, row.length, limit, request);
    if (result <= -2) {
      final through = -result - 2;
      while (expired < row.length && row[expired] <= through) {
        expired++;
      }
      result = plan(
        at,
        expired < row.length ? row[expired] : 0,
        row.length - expired,
        limit,
        request,
      );
    }
    final admitted = result & 255;
    final wait = result >> 8;
    if (admitted > request ||
        admitted > max(0, limit - (row.length - expired)) ||
        wait < 10 ||
        wait > 3600) {
      throw StateError('Invalid history service decision');
    }
    final turn = HistoryOffer._(this, peer, at, row, expired, admitted, wait);
    _turns.remove(peer);
    if (admitted > 0) {
      // Unspent offers do not allocate journal rows. Bound their lifetimes
      // separately so abandoned requests cannot exhaust the peer table.
      if (_turns.length >= _maxPeers) _turns.remove(_turns.keys.first);
      _turns[peer] = turn;
    }
    return turn;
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

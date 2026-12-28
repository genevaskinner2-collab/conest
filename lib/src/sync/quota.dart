import 'dart:ffi';
import 'dart:math';

import '../matrix_native.dart' show conestNativeLibraryCandidates;

enum QuotaRate { held, metered, steady, fast, file }

enum QuotaFlow { receivedHistory, sentHistory, receivedFile, sentFile }

typedef _Native = Int64 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Admit = int Function(int, int, int, int, int);

_Admit? _load() {
  const name = 'conest_sync_quota_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final step = library.lookupFunction<_Native, _Admit>(name, isLeaf: true);
    if (step(1, 0, 0, 0, 1) != 65536 || step(0, 0, 0, 0, 1) != -1) {
      throw StateError('Sync quota ABI mismatch');
    }
    return step;
  }
  return null;
}

class _Cell {
  _Cell(int value) : spent = value, covered = value, durable = value;
  int spent;
  int covered;
  int durable;
  // Lowest coverage since the current write started. A lifecycle flush
  // can queue a smaller snapshot before the writer acknowledges this one.
  int writingLimit = 0;
  Future<bool>? writing;
}

/// One reservation per operation. Handing off a retry is new traffic.
/// No reservation or authorization survives a retired profile.
class QuotaTicket {
  QuotaTicket._(
    this._owner,
    this._cell,
    this._day,
    this._bytes,
    this._flow,
    this._rate,
  ) : _required = _cell.spent;
  final SyncQuota _owner;
  final _Cell _cell;
  final int _day;
  final int _bytes;
  final QuotaFlow _flow;
  final QuotaRate _rate;
  final int _required;
  bool permits(QuotaRate rate, DateTime now) =>
      durable &&
      rate == _rate &&
      now.millisecondsSinceEpoch >= 0 &&
      now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay <= _day;
  bool _settled = false;

  bool get current => !_settled && _owner._day == _day && !_owner._closed;
  // Later reservations cannot force this ticket to extend an older write.
  // An earlier refund may instead reduce the total still in flight.
  bool get durable => current && _cell.durable >= min(_required, _cell.spent);

  // Share an in-flight write only when it actually covered the request.
  Future<bool> ensure(Future<void> Function() persist) async {
    while (current && !durable) {
      final write = _cell.writing ??= _save(persist);
      final ok = await write;
      if (identical(write, _cell.writing)) _cell.writing = null;
      if (!ok) return false;
    }
    return durable;
  }

  Future<bool> _save(Future<void> Function() persist) async {
    _cell.writingLimit = _cell.covered;
    try {
      await persist();
    } catch (_) {
      return false;
    }
    if (_owner._day != _day || _owner._closed) return false;
    _cell.durable = _cell.writingLimit;
    return true;
  }

  void commit() => _settled = true;

  void refund() {
    if (!current) return;
    _settled = true;
    _cell.spent -= _bytes;
    // Keep confirmed prepayment reusable until a clean flush. A failed
    // write must not hold any unconfirmed capacity from another peer.
    _owner._shrink(_cell, _flow.index, max(_cell.spent, _cell.durable));
  }
}

/// One local account, at most 32 authorized sibling identities per UTC day.
/// The four columns are history and file traffic, each in both directions.
/// The vault stores conservative upper bounds. An interrupted application
/// loses unused credit instead of receiving an extra allowance on restart.
class SyncQuota {
  SyncQuota(this.owner, Object? saved) {
    if (saved == null) return;
    if (saved is! List ||
        saved.length != 4 ||
        saved[0] != 1 ||
        saved[1] != owner ||
        saved[2] is! int ||
        saved[2] < 0 ||
        saved[2] > 100000000 ||
        saved[3] is! List ||
        (saved[3] as List).length > 32) {
      _closed = true;
      return;
    }
    _day = saved[2] as int;
    for (final row in saved[3] as List) {
      if (row is! List ||
          row.length != 5 ||
          row[0] is! String ||
          !_hash.hasMatch(row[0]) ||
          _rows.containsKey(row[0])) {
        _closed = true;
        return;
      }
      final cells = <_Cell>[];
      for (var i = 0; i < 4; i++) {
        final amount = row[i + 1];
        if (amount is! int ||
            amount < 0 ||
            amount > (i < 2 ? 256 : 1024) * _mib - _total[i]) {
          _closed = true;
          return;
        }
        cells.add(_Cell(amount));
        _total[i] += amount;
      }
      _rows[row[0] as String] = cells;
    }
  }

  static final _native = _load();
  static bool get isNative => _native != null;
  static const _mib = 1024 * 1024;
  static final _hash = RegExp(r'^[a-f0-9]{64}$');
  final String owner;
  bool _closed = false;
  int _day = -1;
  final _rows = <String, List<_Cell>>{};
  final _total = [0, 0, 0, 0];
  List<Object>? _cached;
  bool _dirty = false;
  bool get dirty => _dirty;
  bool get locked => _closed;

  void close() => _closed = true;

  List<Object>? get snapshot {
    if (_closed || _day < 0) return null;
    return _cached ??= <Object>[
      1,
      owner,
      _day,
      [
        for (final entry in _rows.entries)
          [entry.key, for (final cell in entry.value) cell.covered],
      ],
    ];
  }

  void saved(Object? record) {
    if (record != null && identical(record, _cached)) _dirty = false;
  }

  void _changed() {
    _cached = null;
    _dirty = true;
  }

  void _shrink(_Cell cell, int index, int amount) {
    if (amount >= cell.covered) return;
    _total[index] -= cell.covered - amount;
    cell.covered = amount;
    cell.durable = min(cell.durable, amount);
    cell.writingLimit = min(cell.writingLimit, amount);
    _changed();
  }

  /// Return unused grants on a clean lifecycle flush. In-flight work is
  /// included in spent until explicitly released.
  void trim() {
    for (final cells in _rows.values) {
      for (var i = 0; i < 4; i++) {
        _shrink(cells[i], i, cells[i].spent);
      }
    }
  }

  QuotaTicket? reserve(
    String peer,
    QuotaFlow flow,
    QuotaRate rate,
    int bytes,
    DateTime now, {
    bool batch = true,
  }) {
    final column = flow.index;
    if (_closed ||
        rate == QuotaRate.held ||
        bytes <= 0 ||
        bytes > 1024 * _mib ||
        !_hash.hasMatch(peer) ||
        (column >= 2) != (rate == QuotaRate.file)) {
      return null;
    }
    final stamp = now.millisecondsSinceEpoch;
    if (stamp < 0) return null;
    final day = stamp ~/ Duration.millisecondsPerDay;
    if (day > _day) {
      _rows.clear();
      _total.fillRange(0, 4, 0);
      _day = day;
      _changed();
    }
    // A correction back across midnight cannot refill a day already used.
    final previous = _rows[peer];
    if (previous == null && _rows.length >= 32) return null;
    final cells = previous ?? List.generate(4, (_) => _Cell(0));
    final cell = cells[column];
    final answer = (_native ?? _compat)(
      rate.index,
      cell.spent,
      cell.covered,
      _total[column],
      bytes,
    );
    if (answer == -1) return null;
    if (answer < cell.spent + bytes ||
        answer < cell.covered ||
        answer > 1024 * _mib) {
      throw StateError('Invalid quota decision');
    }
    _rows[peer] = cells;
    cell.spent += bytes;
    final next = batch ? answer : max(cell.spent, cell.covered);
    if (next != cell.covered) {
      _total[column] += next - cell.covered;
      cell.covered = next;
      _changed();
    }
    return QuotaTicket._(this, cell, _day, bytes, flow, rate);
  }

  // Older libraries have no scalar quota entry point.
  static int _compat(int rate, int spent, int covered, int shared, int bytes) {
    final cap = const [0, 8, 32, 256, 1024][rate] * _mib;
    final ceiling = cap - shared + covered;
    final need = spent + bytes;
    if (shared > cap || need > ceiling) return -1;
    if (need <= covered) return covered;
    final quantum = rate == QuotaRate.file.index ? 8 * _mib : 65536;
    return min(ceiling, ((need + quantum - 1) ~/ quantum) * quantum);
  }
}

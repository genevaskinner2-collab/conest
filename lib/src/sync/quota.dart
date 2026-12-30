import 'dart:async';
import 'dart:ffi';
import 'dart:math';

import '../native_library.dart' show conestNativeLibraryCandidates;
import 'accounting.dart' show NativeAccounting;

enum QuotaRate { held, metered, steady, fast, file }

enum QuotaFlow { receivedHistory, sentHistory, receivedFile, sentFile }

typedef SyncQuotaUsage = ({
  int day,
  int receivedHistory,
  int sentHistory,
  int receivedFile,
  int sentFile,
  int? historyLimit,
  int fileLimit,
});

typedef _Native = Int64 Function(Int64, Int64, Int64, Int64, Int64);
typedef _Admit = int Function(int, int, int, int, int);

typedef _NativePull = Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Pull = int Function(int, int, int, int, int, int);

typedef _NativePlan =
    Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int, int, int, int, int);

typedef _NativeDay = Int64 Function(Int64, Int64, Int64, Int64);
typedef _DayStep = int Function(int, int, int, int);

enum _Activity { empty, pending, funded }

enum _Checkpoint { keep, hold, capture, restore }

const _rollover = 1 << 32;
const _limits = [0, 8 << 20, 32 << 20, 256 << 20, 1024 << 20];

class _Backend {
  const _Backend(
    this.admit,
    this.permit,
    this.version, [
    this.day,
    this.pull,
    this.preview,
  ]);
  final _Pull? preview;
  final _Admit? pull;
  final _DayStep? day;
  final _Plan admit;
  final _Admit permit;
  final int version;

  // Older binaries decide byte coverage only. Keep the day and handoff
  // checks identical even when their scalar entry point is absent.
  factory _Backend.legacy(_Admit? step) {
    final decide = step ?? SyncQuota._compat;
    return _Backend(
      (rate, spent, covered, shared, bytes, day, today) {
        if (today <= day) return decide(rate, spent, covered, shared, bytes);
        final next = decide(rate, 0, 0, 0, bytes);
        return next < 0 ? next : _rollover | next;
      },
      (booked, current, day, today, shared) =>
          booked == current &&
              today <= day &&
              shared > 0 &&
              shared <= _limits[current]
          ? 1
          : 0,
      step == null ? 0 : 1,
    );
  }
}

_Backend _load() {
  const name = 'conest_sync_quota_v1';
  const plan = 'conest_sync_quota_v2';
  const permit = 'conest_sync_quota_permit_v1';
  const checkpoint = 'conest_sync_quota_day_v1';
  const preview = 'conest_sync_quota_pull_v1';
  const ranges = 'conest_sync_quota_pull_v2';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    final v2 = library.providesSymbol(plan);
    final hasDay = library.providesSymbol(checkpoint);
    final hasPreview = library.providesSymbol(preview);
    final hasRanges = library.providesSymbol(ranges);
    if ((hasRanges && !hasPreview) ||
        v2 != library.providesSymbol(permit) ||
        (hasDay && !v2) ||
        (hasPreview && !hasDay)) {
      throw StateError('Incomplete sync quota ABI');
    }
    if (v2) {
      final admit = library.lookupFunction<_NativePlan, _Plan>(
        plan,
        isLeaf: true,
      );
      final check = library.lookupFunction<_Native, _Admit>(
        permit,
        isLeaf: true,
      );
      if (admit(1, 0, 0, 0, 1, -1, 0) != (_rollover | 65536) ||
          admit(0, 0, 0, 0, 1, 0, 0) != -1 ||
          check(1, 1, 0, 0, 1) != 1 ||
          check(1, 1, 0, 0, (8 << 20) + 1) != 0) {
        throw StateError('Sync quota ABI mismatch');
      }
      if (!hasDay) return _Backend(admit, check, 2);
      final day = library.lookupFunction<_NativeDay, _DayStep>(
        checkpoint,
        isLeaf: true,
      );
      if (day(1, -2, 2, 1) != _Checkpoint.keep.index ||
          day(1, -2, 2, 2) != _Checkpoint.capture.index ||
          day(1, 0, 0, 0) != _Checkpoint.hold.index ||
          day(1, 0, 2, 1) != _Checkpoint.keep.index ||
          day(1, 0, 2, 2) != _Checkpoint.capture.index ||
          day(1, 0, -1, 0) != _Checkpoint.restore.index ||
          day(1, 1, 0, 0) != -2) {
        throw StateError('Sync quota checkpoint ABI mismatch');
      }
      if (!hasPreview) return _Backend(admit, check, 3, day);
      final pull = library.lookupFunction<_Native, _Admit>(
        preview,
        isLeaf: true,
      );
      if (pull(1, 0, 0, 0, 1) != 0 ||
          pull(5, 0, 0, 0, 1) != 30000 ||
          pull(9, 0, 0, 0, 1) != 86400000 ||
          pull(9, 0, 86400000, 0, 1) != 0 ||
          pull(12, 0, 0, 0, 1) != -2) {
        throw StateError('Sync quota pull ABI mismatch');
      }
      if (!hasRanges) return _Backend(admit, check, 3, day, pull);
      final active = library.lookupFunction<_NativePull, _Pull>(
        ranges,
        isLeaf: true,
      );
      const cap = 1 << 30;
      if (active(1, 0, 0, cap - 2, 1, 1) != 0 ||
          active(1, 0, 0, cap - 1, 1, 1) != (_wakeOnRelease | 86400000) ||
          active(1, 0, 86400000, cap - 1, 1, 1) != 0 ||
          active(1, 0, 0, 0, 1, -1) != -2) {
        throw StateError('Sync quota range ABI mismatch');
      }
      return _Backend(admit, check, 3, day, pull, active);
    }
    if (!library.providesSymbol(name)) break;
    final step = library.lookupFunction<_Native, _Admit>(name, isLeaf: true);
    if (step(1, 0, 0, 0, 1) != 65536 || step(0, 0, 0, 0, 1) != -1) {
      throw StateError('Sync quota ABI mismatch');
    }
    return _Backend.legacy(step);
  }
  return _Backend.legacy(null);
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

const _wakeOnRelease = 1 << 32;
typedef FilePullRange = (Object, int);

// All sibling attempts for one block share one place in the receive
// window. The lease is local to this transfer and never enters a snapshot.
final class _RequestedRange {
  _RequestedRange(this.bytes);
  final int bytes;
  int leases = 0;
  bool receiving = false;
}

/// One reservation per operation. Handing off a retry is new traffic.
/// No reservation or authorization survives a retired profile.
class QuotaTicket {
  QuotaTicket._(
    this._owner,
    this._cell,
    this._generation,
    this._bytes,
    this._flow,
    this._rate,
    this._range,
  ) : _required = _cell.spent;
  final SyncQuota _owner;
  final _Cell _cell;
  final int _generation;
  final int _bytes;
  final QuotaFlow _flow;
  final QuotaRate _rate;
  final _RequestedRange? _range;
  final int _required;
  bool permits(QuotaRate rate, DateTime now) {
    final stamp = now.millisecondsSinceEpoch;
    if (!durable || stamp < 0) return false;
    final today = stamp ~/ Duration.millisecondsPerDay;
    if (!_owner._acceptsDay(today) ||
        (rate == QuotaRate.metered && _owner.meteredHeld(now))) {
      return false;
    }
    return SyncQuota._backend.permit(
          _rate.index,
          rate.index,
          _owner._day,
          today,
          _owner._total[_flow.index],
        ) ==
        1;
  }

  bool _settled = false;

  bool get _active => !_owner._closed && _owner._generation == _generation;
  bool get current => !_settled && _active;
  // Later reservations cannot force this ticket to extend an older write.
  // An earlier refund may instead reduce the total still in flight.
  bool get _blocked =>
      _rate == QuotaRate.metered && _owner._heldOn(_owner._day);

  bool get durable =>
      current && !_blocked && _cell.durable >= min(_required, _cell.spent);

  // Share an in-flight write only when it actually covered the request.
  Future<bool> ensure(Future<void> Function() persist) async {
    while (current && !_blocked && !durable) {
      // Vault capture may synchronously request another reservation.
      // Publish the in-flight write before any application code runs.
      var write = _cell.writing;
      if (write == null) {
        final started = Completer<bool>();
        write = _cell.writing = started.future;
        started.complete(_save(persist));
      }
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
    if (!_active) return false;
    _cell.durable = _cell.writingLimit;
    return true;
  }

  void commit() => _settle(false);

  void refund() => _settle(true);

  void _settle(bool refund) {
    final state = NativeAccounting.settle(
      (_settled ? 1 : 0) | (_owner._closed ? 2 : 0) | (refund ? 4 : 0),
      _generation,
      _owner._generation,
      _cell.spent,
      _cell.covered,
      _cell.durable,
      _bytes,
    );
    if (state == -1) return;
    if (state < 0) throw StateError('Invalid quota settlement.');
    _settled = true;
    if (_flow == QuotaFlow.receivedFile) _owner._pendingFileReceipts--;
    _owner._pendingTickets--;
    if (!refund) {
      _owner._lastCommittedDay = _owner._day;
      _owner._fresh = false;
      _owner._previous = null;
      return;
    }
    _cell.spent = state >> 32;
    final range = _range;
    if (range != null && range.leases > 0) {
      range.receiving = false;
      _owner._receiving -= range.bytes;
    }
    // Keep confirmed prepayment reusable until a clean flush. A failed
    // write must not hold any unconfirmed capacity from another peer.
    _owner._shrink(_cell, _flow.index, state & 0xffffffff);
    _owner._restoreUnusedDay();
  }
}

/// One local account, at most 32 authorized sibling identities per UTC day.
/// The four columns are history and file traffic, each in both directions.
/// The vault stores conservative upper bounds. An interrupted application
/// loses unused credit instead of receiving an extra allowance on restart.
class SyncQuota {
  SyncQuota(
    this.owner,
    Object? saved, {
    int? Function()? meteredHold,
    void Function(List<Object>)? captured,
  }) : _meteredHold = meteredHold,
       _captured = captured,
       _fresh = saved == null {
    if (saved == null) return;
    if (saved is! List ||
        saved.length != 4 ||
        saved[0] is! int ||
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
          (row[0] as String).length != 64 ||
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

  /// Reconcile independently committed encrypted checkpoints without minting
  /// credit. A partially published refund can retain an earlier upper bound.
  static Object? reconcile(String owner, Object? snapshot, Object? checkpoint) {
    final a = SyncQuota(owner, snapshot);
    final b = SyncQuota(owner, checkpoint);
    if (a._closed || b._closed) return false;
    if (snapshot == null) return checkpoint;
    if (checkpoint == null) return snapshot;
    if (NativeAccounting.available) {
      List<int> encode(SyncQuota record) => [
        record._day,
        record._rows.length,
        for (final entry in record._rows.entries) ...[
          for (var i = 0; i < 64; i += 16)
            BigInt.parse(
              entry.key.substring(i, i + 16),
              radix: 16,
            ).toSigned(64).toInt(),
          for (final cell in entry.value) cell.spent,
        ],
      ];
      final merged = NativeAccounting.reconcile(0, encode(a), encode(b));
      if (merged.isEmpty) return false;
      final rows = <List<Object>>[];
      for (var i = 2; i < merged.length; i += 8) {
        final peer = [
          for (var j = 0; j < 4; j++)
            BigInt.from(
              merged[i + j],
            ).toUnsigned(64).toRadixString(16).padLeft(16, '0'),
        ].join();
        rows.add([peer, ...merged.sublist(i + 4, i + 8)]);
      }
      return [1, owner, merged[0], rows];
    }
    if (a._day != b._day) return a._day > b._day ? snapshot : checkpoint;
    final rows = <List<Object>>[];
    final totals = [0, 0, 0, 0];
    final peers = {...a._rows.keys, ...b._rows.keys};
    if (peers.length > 32) return false;
    for (final peer in peers) {
      final left = a._rows[peer];
      final right = b._rows[peer];
      final values = <int>[];
      for (var i = 0; i < 4; i++) {
        final spent = max(left?[i].spent ?? 0, right?[i].spent ?? 0);
        totals[i] += spent;
        if (totals[i] > (i < 2 ? 256 : 1024) * _mib) return false;
        values.add(spent);
      }
      rows.add([peer, ...values]);
    }
    return [1, owner, a._day, rows];
  }

  static final _backend = _load();
  static bool get isNative => _backend.version != 0;
  static int get nativeVersion => _backend.version;
  static bool get nativeFilePull => _backend.pull != null;
  static bool get nativePullWindow => _backend.preview != null;
  static const _mib = 1024 * 1024;
  static final _hash = RegExp(r'^[a-f0-9]{64}$');
  final String owner;
  // The vault can discover missing evidence during an in-flight write.
  // Read its live decision again at handoff, even for prepaid grants.
  final int? Function()? _meteredHold;
  final void Function(List<Object>)? _captured;

  bool _heldOn(int day) {
    final through = _meteredHold?.call();
    return through != null && day <= through;
  }

  bool meteredHeld(DateTime now) =>
      _heldOn(now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay);

  // Once a funded turn is retired it may have reached the network.
  // Restoring that checkpoint clears durable credit, never its provenance.
  bool _fresh;
  bool _closed = false;
  int _day = -1;
  // A sealed grant may predate handoff. Only a commit observed by this
  // open ledger establishes that the new day actually carried traffic.
  int _lastCommittedDay = -1;
  int _generation = 0;
  int _pendingFileReceipts = 0;
  int _pendingTickets = 0;
  var _rows = <String, List<_Cell>>{};
  ({int day, Map<String, List<_Cell>> rows})? _previous;
  final _total = [0, 0, 0, 0];
  List<Object>? _cached;
  bool _dirty = false;
  bool get dirty => _dirty;
  bool get locked => _closed;

  /// Read-only status, using the same clock fence as admission. Pending
  /// work counts against the cap. Unspent prepayment can still be reclaimed.
  /// After a restart a sealed high-water mark counts in full until rollover.
  SyncQuotaUsage? usage(DateTime now, QuotaRate history) {
    final stamp = now.millisecondsSinceEpoch;
    if (_closed || stamp < 0 || history == QuotaRate.file) return null;
    final today = stamp ~/ Duration.millisecondsPerDay;
    if (!_acceptsDay(today)) return null;
    final spent = [0, 0, 0, 0];
    if (today <= _day) {
      for (final cells in _rows.values) {
        for (var i = 0; i < spent.length; i++) {
          spent[i] += cells[i].spent;
        }
      }
    }
    return (
      day: max(today, _day),
      receivedHistory: spent[QuotaFlow.receivedHistory.index],
      sentHistory: spent[QuotaFlow.sentHistory.index],
      receivedFile: spent[QuotaFlow.receivedFile.index],
      sentFile: spent[QuotaFlow.sentFile.index],
      historyLimit:
          history == QuotaRate.held ||
              (history == QuotaRate.metered && meteredHeld(now))
          ? null
          : _limits[history.index],
      fileLimit: _limits[QuotaRate.file.index],
    );
  }

  // Hash a link for preflight only under pressure. Arrival always binds
  // the actual peer again before accounting for its verified range.
  bool get needsFilePeer => _rows.length >= 32;

  // A full ledger can still serve an existing row or reclaim a row on
  // which no traffic was spent. Keep previews and route selection aligned.
  bool hasFileSlot(String? peer) =>
      !_closed &&
      (!needsFilePeer || _rows.containsKey(peer) || _unusedPeer() != null);

  final _requests = <FilePullRange, _RequestedRange>{};
  final _waiting = Map<Object, void Function()>.identity();
  int _outstanding = 0;
  int _receiving = 0;
  bool _scheduled = false;

  bool receivingFileRange(FilePullRange range) =>
      _requests[range]?.receiving == true;

  // Attach only after admission to the exact source turn. A response
  // covers its range via the normal durable ticket while being written.
  void Function()? trackFilePull(FilePullRange range, int bytes) {
    if (_closed || bytes <= 0 || bytes > _limits[QuotaRate.file.index]) {
      return null;
    }
    final entry = _requests[range] ?? _RequestedRange(bytes);
    if (entry.bytes != bytes || entry.receiving) return null;
    if (entry.leases == 0) {
      if (_outstanding > _limits[QuotaRate.file.index] - bytes) return null;
      _requests[range] = entry;
      _outstanding += bytes;
    }
    entry.leases++;
    var active = true;
    return () {
      if (!active || _closed) return;
      active = false;
      if (--entry.leases != 0) return;
      _requests.remove(range);
      _outstanding -= entry.bytes;
      if (entry.receiving) _receiving -= entry.bytes;
      // Do not refill while the planner is mutating its request table.
      if (_waiting.isEmpty || _scheduled) return;
      _scheduled = true;
      scheduleMicrotask(() {
        _scheduled = false;
        final wakes = _waiting.values.toList(growable: false);
        _waiting.clear();
        for (final wake in wakes) {
          if (_closed) return;
          wake();
        }
      });
    };
  }

  Duration? filePullDelay(
    int bytes,
    DateTime now, {
    String? peer,
    FilePullRange? range,
    void Function()? onRelease,
  }) {
    final stamp = now.millisecondsSinceEpoch;
    final limit = _limits[QuotaRate.file.index];
    if (_closed || stamp < 0 || bytes <= 0 || bytes > limit) return null;
    final own = range == null ? null : _requests[range];
    if (own != null && (own.receiving || bytes != own.bytes)) return null;
    final today = stamp ~/ Duration.millisecondsPerDay;
    // A verified, unsettled receipt is already counted in today's debit.
    // Tomorrow the debit expires but the range can still be in flight.
    final pending =
        _outstanding - (own?.bytes ?? 0) - (today <= _day ? _receiving : 0);
    final available = hasFileSlot(peer);
    final accepted = _acceptsDay(today);
    final settling = _pendingFileReceipts > 0 || _previous != null || _fresh;
    final column = QuotaFlow.receivedFile.index;
    var shared = _total[column];
    if (today <= _day && shared > limit - bytes - pending) {
      // Mirror reserve's second pass over reclaimable prepayment. A sealed
      // row loaded after interruption already counts as entirely spent.
      shared = 0;
      for (final cells in _rows.values) {
        shared += cells[column].spent;
      }
    }
    final slots = available ? 0 : (_pendingTickets > 0 ? 4 : 8);
    final flags = slots | (accepted ? 1 : 0) | (settling ? 2 : 0);
    final active = _backend.preview;
    final int result;
    if (active != null) {
      result = active(flags, _day, stamp, shared, bytes, pending);
    } else {
      final midnight =
          Duration.millisecondsPerDay - stamp % Duration.millisecondsPerDay;
      final pull = _backend.pull;
      final int delay;
      if (pull != null) {
        delay = pull(flags, _day, stamp, shared, bytes);
      } else if (accepted &&
          (available || today > _day) &&
          _backend.admit(
                QuotaRate.file.index,
                0,
                0,
                shared,
                bytes,
                _day,
                today,
              ) >=
              0) {
        delay = 0;
      } else {
        delay = settling || slots == 4 ? min(30000, midnight) : midnight;
      }
      final charged = today <= _day ? shared : 0;
      result = delay == 0 && pending > limit - charged - bytes
          ? _wakeOnRelease | midnight
          : delay;
    }
    final delay = result & ~_wakeOnRelease;
    if (delay < 0 || delay > Duration.millisecondsPerDay) {
      throw StateError('Invalid quota pull decision');
    }
    if (range != null &&
        onRelease != null &&
        (result & _wakeOnRelease != 0 ||
            (delay > 0 && _pendingFileReceipts > 0))) {
      _waiting[range.$1] = onRelease;
    }
    return Duration(milliseconds: delay);
  }

  void _retireTickets() {
    _generation++;
    // A provisional receipt from the preceding generation can no longer
    // commit. Its outstanding lease is still live until retired.
    if (_receiving > 0) {
      for (final request in _requests.values) {
        request.receiving = false;
      }
      _receiving = 0;
    }
    _pendingFileReceipts = 0;
    _pendingTickets = 0;
  }

  void close() {
    _closed = true;
    _requests.clear();
    _waiting.clear();
    _outstanding = 0;
    _receiving = 0;
  }

  List<Object>? get snapshot {
    if (_closed || _day < 0) return null;
    // Identity acknowledges the whole record, including each peer row.
    if (_cached != null) return _cached;
    final result = _cached = List<Object>.unmodifiable([
      1,
      owner,
      _day,
      List<List<Object>>.unmodifiable(
        _rows.entries.map(
          (entry) => List<Object>.unmodifiable([
            entry.key,
            for (final cell in entry.value) cell.covered,
          ]),
        ),
      ),
    ]);
    _captured?.call(result);
    return result;
  }

  void saved(Object? record) {
    if (record != null && identical(record, _cached)) _dirty = false;
  }

  // At most 32 rows, only needed during a provisional rollover.
  _Activity _activity() {
    var result = _Activity.empty;
    for (final row in _rows.values) {
      for (final cell in row) {
        if (cell.spent == 0) continue;
        if (cell.durable > 0) return _Activity.funded;
        result = _Activity.pending;
      }
    }
    return result;
  }

  _Checkpoint _checkpoint(int? today) {
    final prior = _previous;
    final existing = !_fresh && prior == null;
    final activity = existing || (today != null && today <= _day)
        ? _Activity.empty
        : _activity();
    final step = _backend.day;
    if (step != null) {
      final predecessor = prior?.day ?? (_fresh ? -2 : -1);
      final code = step(_day, predecessor, today ?? -1, activity.index);
      if (code < 0 || code >= _Checkpoint.values.length) {
        throw StateError('Invalid quota checkpoint');
      }
      return _Checkpoint.values[code];
    }
    // Libraries predating the checkpoint command.
    if (today == null) {
      return prior != null && activity == _Activity.empty
          ? _Checkpoint.restore
          : _Checkpoint.keep;
    }
    if (today < _day && !existing) return _Checkpoint.hold;
    if (today > _day && (existing || activity == _Activity.funded)) {
      return _Checkpoint.capture;
    }
    return _Checkpoint.keep;
  }

  bool _acceptsDay(int day) =>
      day >= _day ||
      (_checkpoint(day) == _Checkpoint.keep && _lastCommittedDay == _day);

  // A cancelled or failed reservation must not erase a spent day when
  // the clock is corrected. Retire both sets of tickets, including writes
  // still waiting on disk. Only actual or pending traffic carries over.
  void _restoreUnusedDay() {
    final prior = _previous;
    if (prior == null) {
      _resetUnusedStart();
      return;
    }
    if (_checkpoint(null) != _Checkpoint.restore) return;
    _previous = null;
    _retireTickets();
    _day = prior.day;
    _rows = prior.rows;
    _total.fillRange(0, 4, 0);
    for (final cells in _rows.values) {
      for (var i = 0; i < cells.length; i++) {
        final cell = cells[i];
        cell.writing = null;
        cell.durable = 0;
        cell.covered = cell.spent;
        _total[i] += cell.spent;
      }
    }
    _changed();
  }

  // A first reservation can be cancelled after an incorrect clock reading.
  // Only a ledger created here can prove it has never carried traffic. Even
  // an all-zero imported record might have replaced a previously spent day.
  // Write an explicit empty epoch record so the next vault save replaces
  // any sealed grant. A null record would leave the old value in the vault.
  void _resetUnusedStart() {
    if (!_fresh || _day <= 0 || _total.any((bytes) => bytes != 0)) {
      return;
    }
    _retireTickets();
    for (final cells in _rows.values) {
      for (final cell in cells) {
        cell.writing = null;
      }
    }
    _day = 0;
    _changed();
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
    _resetUnusedStart();
  }

  // Prefer empty rows. Under pressure an unused paid grant can also
  // be retired. Restored coverage, committed traffic and in-flight work
  // all count as spent, so none of them can be evicted.
  String? _unusedPeer() {
    String? unused;
    for (final row in _rows.entries) {
      if (row.value.every((cell) => cell.covered == 0)) return row.key;
      if (row.value.every((cell) => cell.spent == 0)) unused ??= row.key;
    }
    return unused;
  }

  QuotaTicket? reserve(
    String peer,
    QuotaFlow flow,
    QuotaRate rate,
    int bytes,
    DateTime now, {
    bool batch = true,
    FilePullRange? range,
  }) {
    final request = range == null ? null : _requests[range];
    if (request != null &&
        (flow != QuotaFlow.receivedFile ||
            request.receiving ||
            request.bytes != bytes)) {
      return null;
    }
    final column = flow.index;
    if (_closed ||
        rate == QuotaRate.held ||
        (rate == QuotaRate.metered && meteredHeld(now)) ||
        bytes <= 0 ||
        bytes > 1024 * _mib ||
        peer.length != 64 ||
        (column >= 2) != (rate == QuotaRate.file)) {
      return null;
    }
    final stamp = now.millisecondsSinceEpoch;
    if (stamp < 0) return null;
    final day = stamp ~/ Duration.millisecondsPerDay;
    if (!_acceptsDay(day)) return null;
    final old = _rows[peer];
    // Restored and admitted rows already have validated peer keys.
    if (old == null && !_hash.hasMatch(peer)) return null;
    final prior = old?[column];
    var result = _backend.admit(
      rate.index,
      prior?.spent ?? 0,
      prior?.covered ?? 0,
      _total[column],
      bytes,
      _day,
      day,
    );
    // A grant can be partly used or exceed a newly reduced allowance.
    // Ask the same policy about a clean flush before refusing. Spent
    // includes pending tickets and the entire restored high-water mark.
    // Only trim after both the byte and peer checks have succeeded.
    var reclaim = false;
    if (result == -1 && day <= _day && _total[column] != 0) {
      var shared = 0;
      for (final cells in _rows.values) {
        shared += cells[column].spent;
      }
      if (shared == _total[column]) return null;
      final spent = prior?.spent ?? 0;
      result = _backend.admit(
        rate.index,
        spent,
        spent,
        shared,
        bytes,
        _day,
        day,
      );
      reclaim = true;
    }
    if (result == -1) return null;
    final rollover = result >= _rollover;
    final answer = rollover ? result - _rollover : result;
    final previous = rollover ? null : old;
    final cells = previous ?? List.generate(4, (_) => _Cell(0));
    final cell = cells[column];
    if (rollover != (day > _day) ||
        answer < cell.spent + bytes ||
        (!reclaim && answer < cell.covered) ||
        answer > 1024 * _mib) {
      throw StateError('Invalid quota decision');
    }
    // Never change a ledger on refusal, including a failed request that
    // observed a later date just before a clock correction.
    if (rollover) {
      if (_day >= 0 && _checkpoint(day) == _Checkpoint.capture) {
        _fresh = false;
        _previous = (day: _day, rows: _rows);
      }
      _retireTickets();
      _rows = {};
      _total.fillRange(0, 4, 0);
      _day = day;
    } else if (previous == null && _rows.length >= 32) {
      final empty = _unusedPeer();
      if (empty == null) return null;
      final retired = _rows.remove(empty)!;
      for (var i = 0; i < retired.length; i++) {
        _total[i] -= retired[i].covered;
      }
    }
    if (reclaim) {
      for (final row in _rows.values) {
        final other = row[column];
        // A paid prefix for this peer remains usable. Moving any of
        // those bytes to another peer requires a new durable write.
        _shrink(other, column, other == prior ? answer : other.spent);
      }
    }
    if (previous == null) _rows[peer] = cells;
    _pendingTickets++;
    if (flow == QuotaFlow.receivedFile) _pendingFileReceipts++;
    cell.spent += bytes;
    final next = batch ? answer : max(cell.spent, cell.covered);
    if (next != cell.covered) {
      _total[column] += next - cell.covered;
      cell.covered = next;
      _changed();
    }
    if (request != null) {
      request.receiving = true;
      _receiving += bytes;
    }
    return QuotaTicket._(this, cell, _generation, bytes, flow, rate, request);
  }

  // Older libraries have no scalar quota entry point.
  static int _compat(int rate, int spent, int covered, int shared, int bytes) {
    final cap = _limits[rate];
    final ceiling = cap - shared + covered;
    final need = spent + bytes;
    if (shared > cap || need > ceiling) return -1;
    if (need <= covered) return covered;
    final quantum = rate == QuotaRate.file.index ? 8 * _mib : 65536;
    return min(ceiling, ((need + quantum - 1) ~/ quantum) * quantum);
  }
}

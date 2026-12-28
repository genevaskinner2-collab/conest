import 'dart:async';

import 'limits/network_limiter.dart';

bool receiptDiagnosticsAllowed({
  required bool requested,
  required bool debugChannel,
  required bool releaseMode,
}) => requested && debugChannel && !releaseMode;

enum ReceiptDiagnosticKind { delivered, read }

/// Private lab evidence, never delivery state. All exported keys are local
/// ordinals. Raw lookup keys, exception text and wall timestamps stay out.
/// Rows are updated in place; retries cannot grow an unbounded event log.
class ReceiptDiagnostics {
  ReceiptDiagnostics({int Function()? micros, DateTime Function()? policyClock})
    : _micros = micros ?? _clock(),
      _policyClock = policyClock {
    _origin = _micros();
    _policyOrigin = policyClock?.call();
  }

  static const maxPeers = 16;
  static const maxConversations = 32;
  static const maxQueues = 64;
  static const maxReceipts = 256;
  static const maxWorkers = 128;
  static const maxAttempts = 256;
  static const maxRests = 64;
  static const maxBatch = 32;
  final int Function() _micros;
  final DateTime Function()? _policyClock;
  late final int _origin;
  DateTime? _policyOrigin;
  final _peers = <String, int>{};
  final _conversations = <String, int>{};
  final _queues = <String, int>{};
  final _conversationQueues = <(int, int), int>{};
  final _workerLanes = <String, int>{};
  final _receipts = <String, int>{};
  final _rests = <Object, int>{};
  final _activeWorkers = <String, int>{};
  final _queueRows = <Map<String, Object>>[];
  final _receiptRows = <Map<String, Object>>[];
  final _workerRows = <Map<String, Object>>[];
  final _attemptRows = <Map<String, Object>>[];
  final _restRows = <Map<String, Object>>[];
  final _dropped = <String, int>{};
  bool _closed = false;
  final _baseline = <String, int>{};
  void baseline({
    required int running,
    required int waiting,
    required int pending,
  }) {
    if (_closed) return;
    _baseline.addAll({
      'running': running,
      'waiting': waiting,
      'pending': pending,
    });
  }

  int _minClockShift = 0;
  int _maxClockShift = 0;
  int get now => _micros() - _origin;
  bool get closed => _closed;

  int _drop(String kind) {
    _dropped[kind] = (_dropped[kind] ?? 0) + 1;
    return 0;
  }

  int _slot<K>(Map<K, int> slots, K key, int cap, String kind) =>
      slots[key] ??
      (slots.length == cap ? _drop(kind) : slots[key] = slots.length + 1);

  Map<String, Object> _stamp() {
    final us = now;
    final policy = _policyClock;
    final shift = policy == null
        ? 0
        : policy().difference(_policyOrigin!).inMicroseconds - us;
    if (shift < _minClockShift) _minClockShift = shift;
    if (shift > _maxClockShift) _maxClockShift = shift;
    return {'us': us, if (policy != null) 'clockShiftUs': shift};
  }

  void registerQueue(String key, String peer, String conversation) {
    if (_closed || _queues.containsKey(key)) return;
    if (_queues.length == maxQueues) {
      _drop('queues');
      return;
    }
    final p = _slot(_peers, peer, maxPeers, 'peers');
    final c = _slot(
      _conversations,
      conversation,
      maxConversations,
      'conversations',
    );
    if (p == 0 || c == 0) return;
    // File completions have their own worker, but both it and the retry
    // worker drain the same peer/conversation obligations. Track their
    // overlap independently without assigning two queues to one receipt.
    _workerLanes[key] = _workerLanes.length + 1;
    if (_conversationQueues[(p, c)] case final existing?) {
      _queues[key] = existing;
      return;
    }
    final id = _conversationQueues[(p, c)] = _queues[key] =
        _queueRows.length + 1;
    _queueRows.add({'id': id, 'peer': p, 'conversation': c});
  }

  void enqueue(
    String key,
    String queue,
    ReceiptDiagnosticKind kind, {
    bool preexisting = false,
  }) {
    if (_closed) return;
    if (_receipts[key] case final known?) {
      final row = _receiptRows[known - 1];
      if (row.remove('clearedUs') != null) {
        row['requeues'] = (row['requeues'] as int? ?? 0) + 1;
        row['lastRequeuedUs'] = now;
      }
      return;
    }
    final q = _queues[queue];
    if (q == null) return;
    if (_receipts.length == maxReceipts) {
      _drop('receipts');
      return;
    }
    final id = _receipts[key] = _receiptRows.length + 1;
    _receiptRows.add({
      'id': id,
      'queue': q,
      'kind': kind.name,
      if (preexisting) 'preexisting': true else 'enqueuedUs': now,
      'queuedDuringWorker': ?_activeWorkers[queue],
    });
  }

  void scheduled(
    String key, {
    required bool alreadyRunning,
    required int running,
    required int waiting,
  }) {
    if (_closed) return;
    final id = _queues[key];
    if (id == null) return;
    final row = _queueRows[id - 1];
    row['schedules'] = (row['schedules'] as int? ?? 0) + 1;
    row['lastScheduled'] = _stamp();
    row['lastDisposition'] = alreadyRunning ? 'alreadyRunning' : 'queued';
    row['runningAtSchedule'] = running;
    row['waitingAtSchedule'] = waiting;
    if (alreadyRunning) {
      row['alreadyRunning'] = (row['alreadyRunning'] as int? ?? 0) + 1;
      row['lastAlreadyRunningUs'] = now;
    }
  }

  ReceiptDiagnosticWorker? worker(String key) {
    if (_closed) return null;
    final queue = _queues[key];
    if (queue == null) return null;
    if (_workerRows.length == maxWorkers) {
      _drop('workers');
      return null;
    }
    final id = _workerRows.length + 1;
    final row = <String, Object>{
      'id': id,
      'queue': queue,
      'lane': _workerLanes[key]!,
      'start': _stamp(),
    };
    _workerRows.add(row);
    _activeWorkers[key] = id;
    return ReceiptDiagnosticWorker._(this, key, row);
  }

  ReceiptDiagnosticAttempt? attempt(String queue, Iterable<String> receipts) {
    if (_closed) return null;
    final q = _queues[queue];
    if (q == null) return null;
    if (_attemptRows.length == maxAttempts) {
      _drop('attempts');
      return null;
    }
    final ids = <int>[];
    var members = 0;
    for (final key in receipts.take(maxBatch + 1)) {
      if (++members > maxBatch) {
        _drop('batchMembers');
        break;
      }
      if (_receipts[key] case final id?) {
        ids.add(id);
      } else {
        _drop('untrackedReceiptRefs');
      }
    }
    final id = _attemptRows.length + 1;
    final row = <String, Object>{
      'id': id,
      'queue': q,
      'receipts': ids,
      if (members > maxBatch) 'batchTruncated': true,
      'start': _stamp(),
      'worker': ?_activeWorkers[queue],
    };
    _attemptRows.add(row);
    for (final receipt in ids) {
      final r = _receiptRows[receipt - 1];
      r.putIfAbsent('firstDispatchUs', () => now);
      r.putIfAbsent('firstAttempt', () => id);
      r['lastAttempt'] = id;
    }
    return ReceiptDiagnosticAttempt._(this, row);
  }

  void rest(String key, Object epoch, Duration remaining) {
    if (_closed) return;
    final receipt = _receipts[key];
    if (receipt == null) return;
    final id = _slot(_rests, epoch, maxRests, 'rests');
    if (id == 0) return;
    if (_restRows.length < id) {
      _restRows.add({'id': id, 'firstObserved': _stamp()});
    }
    final row = _receiptRows[receipt - 1];
    final stamp = _stamp();
    row.putIfAbsent('firstRest', () => stamp);
    row['lastRest'] = stamp;
    row['restEpoch'] = id;
    row['restRemainingMs'] = remaining.inMilliseconds;
    row['restChecks'] = (row['restChecks'] as int? ?? 0) + 1;
  }

  void failure(Object epoch, String peer, Duration remaining) {
    if (_closed) return;
    final p = _peers[peer];
    if (p == null) return;
    final id = _slot(_rests, epoch, maxRests, 'rests');
    if (id == 0) return;
    if (_restRows.length < id) {
      _restRows.add({'id': id, 'firstObserved': _stamp()});
    }
    _restRows[id - 1].putIfAbsent('set', _stamp);
    _restRows[id - 1].addAll({
      'peer': p,
      'remainingMs': remaining.inMilliseconds,
    });
  }

  void recovered(Object epoch) {
    if (_closed) return;
    if (_rests[epoch] case final id?) _restRows[id - 1]['cleared'] = _stamp();
  }

  void retry(String key, Duration remaining) {
    if (_closed) return;
    final id = _receipts[key];
    if (id == null) return;
    final row = _receiptRows[id - 1];
    row['lastRetryCheck'] = _stamp();
    row['retryRemainingMs'] = remaining.inMilliseconds;
  }

  void clear(String key) {
    if (_closed) return;
    if (_receipts[key] case final id?) _receiptRows[id - 1]['clearedUs'] = now;
  }

  void close() {
    _closed = true;
    _peers.clear();
    _conversations.clear();
    _queues.clear();
    _conversationQueues.clear();
    _workerLanes.clear();
    _receipts.clear();
    _rests.clear();
    _activeWorkers.clear();
  }

  Map<String, Object> toJson() => {
    'schema': 1,
    'closed': _closed,
    'preexisting': Map<String, int>.of(_baseline),
    'clock': 'monotonicUs',
    'clockShiftUs': {'min': _minClockShift, 'max': _maxClockShift},
    'queues': _queueRows.map(Map<String, Object>.of).toList(),
    'receipts': _receiptRows.map(Map<String, Object>.of).toList(),
    'workers': _workerRows.map(Map<String, Object>.of).toList(),
    'attempts': _attemptRows.map(Map<String, Object>.of).toList(),
    'rests': _restRows.map(Map<String, Object>.of).toList(),
    'dropped': Map<String, int>.of(_dropped),
    'limits': {
      'peers': maxPeers,
      'conversations': maxConversations,
      'queues': maxQueues,
      'receipts': maxReceipts,
      'workers': maxWorkers,
      'attempts': maxAttempts,
      'rests': maxRests,
      'batch': maxBatch,
    },
    'evidenceLimits': [
      'preexisting receipts have unknown enqueue time',
      'repeat obligations share a receipt ordinal; requeues are counted',
      'transport wait includes route admission and fallback, not only server time',
      'success is local send completion, not proof of peer receipt',
      'clockShiftUs is a relative policy-clock difference, not a wall timestamp',
      'dropped rows and untracked preexisting workers limit correlation',
    ],
  };
}

int Function() _clock() {
  final watch = Stopwatch()..start();
  return () => watch.elapsedMicroseconds;
}

class ReceiptDiagnosticWorker {
  ReceiptDiagnosticWorker._(this._trace, this._key, this._row);
  final ReceiptDiagnostics _trace;
  final String _key;
  final Map<String, Object> _row;
  void stalled(Duration expected) {
    if (_trace.closed) return;
    final stamp = _trace._stamp();
    _row['stall'] = stamp;
    final start = (_row['start'] as Map)['us'] as int;
    _row['timerLateUs'] =
        ((stamp['us'] as int) - start - expected.inMicroseconds).clamp(
          0,
          1 << 62,
        );
  }

  void finish() {
    if (_trace.closed) return;
    _row['end'] = _trace._stamp();
    if (_trace._activeWorkers[_key] == _row['id']) {
      _trace._activeWorkers.remove(_key);
    }
  }
}

class ReceiptDiagnosticAttempt {
  ReceiptDiagnosticAttempt._(this._trace, this._row);
  final ReceiptDiagnostics _trace;
  final Map<String, Object> _row;
  void encrypted() {
    if (!_trace.closed) _row['encrypted'] = _trace._stamp();
  }

  void transport() {
    if (!_trace.closed) _row['transport'] = _trace._stamp();
  }

  void finish([Object? error]) {
    if (_trace.closed) return;
    _row['end'] = _trace._stamp();
    _row['outcome'] = switch (error) {
      null => 'sent',
      LimiterRefused() => 'limiterRefused',
      ServerSlowDown() => 'serverSlowDown',
      TimeoutException() => 'timeout',
      _ => 'error',
    };
    if (error is ServerSlowDown && error.slowDownFor != null) {
      _row['retryInMs'] = error.slowDownFor!.inMilliseconds;
    }
    if (error is LimiterRefused) {
      _row['sendAttempted'] = error.sendAttempted;
      _row['refusal'] = error.reason.name;
      if (error.retryIn case final delay?) {
        _row['retryInMs'] = delay.inMilliseconds;
      }
    }
  }
}

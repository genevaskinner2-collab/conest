import 'dart:ffi';

import 'package:ffi/ffi.dart' show malloc;

import '../native_library.dart' show conestNativeLibraryCandidates;
import '../transfer/own_device_sync_policy.dart' show SyncTraffic;

export 'linked_receipt.dart' show LinkedReceipt, LinkedReceiptPolicy, ReceiptUpdate;

typedef _Native = Int64 Function(Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int);
typedef _RetireNative = Int32 Function(Pointer<Uint64>, Uint32, Uint32);
typedef _Retire = int Function(Pointer<Uint64>, int, int);
typedef _ReceivedNative =
    Int32 Function(Pointer<Uint32>, Uint32, Uint32, Uint32, Uint32, Uint32);
typedef _Received = int Function(Pointer<Uint32>, int, int, int, int, int);

typedef SyncQueueKey = ({String type, String? chat, String? id, String? to});
typedef SyncQueueSlot = ({SyncQueueKey? key, int priority});

DynamicLibrary? _loadQueueLibrary() {
  for (final path in conestNativeLibraryCandidates()) {
    try {
      return DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
  }
  return null;
}

enum SyncResume { keep, renew, discard }

enum _Kind {
  unknown,
  control,
  request,
  page,
  digest,
  wait,
  inventory,
  query,
  group,
  telegram,
}

/// Policy for a queued own-device event. Never passes plaintext, an
/// absolute timestamp or an account identifier to the native planner.
final class SyncOutbox {
  const SyncOutbox._(this._bits);
  final int _bits;

  SyncTraffic get traffic => SyncTraffic.values[_bits & 3];
  bool get dropPaused => _bits & 4 != 0;
  bool get dropUnconfirmed => _bits & 8 != 0;
  SyncResume get resume => SyncResume.values[(_bits >> 4) & 3];
  bool get expired => _bits & 64 != 0;
  Duration get retryDelay => Duration(seconds: _bits >> 7);

  static final _native = _bind();
  static bool get isNative => _native != null;
  static final _immediate = List<SyncOutbox?>.filled(_Kind.values.length, null);

  static final _library = _loadQueueLibrary();

  static _Plan? _bind() {
    const symbol = 'conest_sync_queue_v1';
    final lib = _library;
    if (lib == null || !lib.providesSymbol(symbol)) return null;
    final call = lib.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
    if (call(_Kind.page.index, 0, 0) != (5 << 7 | 13) ||
        call(_Kind.wait.index, 0, 31) != (30 << 7 | 32) ||
        call(_Kind.query.index, 1300000000000, 150) != (1800 << 7 | 94) ||
        call(-1, 0, 0) != -1) {
      throw StateError('Sync outbox ABI mismatch');
    }
    return call;
  }

  static final _nativeSlot = _bindSlot();
  static bool get nativeSlot => _nativeSlot != null;
  static final _slots = List<int?>.filled(15 * 8 + 1, null);

  static _Plan? _bindSlot() {
    const symbol = 'conest_sync_queue_slot_v1';
    final lib = _library;
    if (lib == null || !lib.providesSymbol(symbol)) return null;
    final call = lib.lookupFunction<_Native, _Plan>(symbol, isLeaf: true);
    if (call(4, 2, 1) != 10 ||
        call(5, 0, 1) != 0 ||
        call(6, 4, 1) != 28 ||
        call(12, 0, 1) != 24 ||
        call(14, 3, 0) != 32 ||
        call(14, 3, 1) != 27 ||
        call(15, 0, 0) != -1) {
      throw StateError('Sync queue slot ABI mismatch');
    }
    return call;
  }

  static const _batch = 1024;
  static final _nativeRetire = _bindRetire();
  static bool get nativeRetire => _nativeRetire != null;

  static _Retire? _bindRetire() {
    const symbol = 'conest_sync_queue_retire_v1';
    final lib = _library;
    if (lib == null || !lib.providesSymbol(symbol)) return null;
    final call = lib.lookupFunction<_RetireNative, _Retire>(
      symbol,
      isLeaf: true,
    );
    final buffer = malloc<Uint64>(12);
    try {
      final words = buffer.asTypedList(12)
        ..setAll(0, [2, 0, 0, 0, 10, 1, 0, 5, 2, 0, 5, 3]);
      if (call(nullptr, 1, 1) != -1 ||
          call(buffer, 4, 0) != -1 ||
          call(buffer, 4, 4) != 1 ||
          words[2] != 2) {
        throw StateError('Sync queue retirement ABI mismatch');
      }
    } finally {
      malloc.free(buffer);
    }
    return call;
  }

  /// Make room for one incoming event on a single peer. [positions] are
  /// in queue order after any superseded rows have been removed. The
  /// result is a set of positions. Survivors keep their original order.
  static List<int> retire(
    List<int> positions,
    int capacity, {
    required int Function(int) priority,
    required int Function(int) createdAt,
  }) {
    RangeError.checkValueInInterval(capacity, 1, _batch, 'capacity');
    final count = positions.length;
    if (count < capacity) return const [];
    final call = _nativeRetire;
    if (call == null) {
      // Older libraries lack the batch planner. Preserve the old ordering
      // by priority, creation time, then original queue position.
      final order = [for (final i in positions) (priority(i), createdAt(i), i)]
        ..sort((a, b) {
          final rank = a.$1.compareTo(b.$1);
          if (rank != 0) return rank;
          final time = a.$2.compareTo(b.$2);
          return time != 0 ? time : a.$3.compareTo(b.$3);
        });
      return [for (final row in order.take(count - capacity + 1)) row.$3];
    }

    // Encode the whole DateTime range as unsigned distances from the
    // earliest row. An oversized restored queue uses the same origin and
    // stable ordinal across every batch.
    var first = createdAt(positions.first);
    for (var i = 1; i < count; i++) {
      final time = createdAt(positions[i]);
      if (time < first) first = time;
    }
    final size = count < _batch ? count : _batch;
    final buffer = malloc<Uint64>(size * 3);
    try {
      final words = buffer.asTypedList(size * 3);
      final removed = <int>[];
      var retained = 0;
      var next = 0;
      while (next < count) {
        var n = retained;
        while (n < size && next < count) {
          final i = positions[next];
          words[n * 3] = priority(i);
          words[n * 3 + 1] = createdAt(i) - first;
          words[n * 3 + 2] = next;
          n++;
          next++;
        }
        final drop = call(buffer, n, capacity);
        if (drop != n - capacity + 1) {
          throw StateError('Invalid sync queue retirement count');
        }
        for (var i = 0; i < drop; i++) {
          final index = words[i * 3 + 2];
          if (index < 0 || index >= next) {
            throw StateError('Invalid sync queue retirement index');
          }
          removed.add(positions[index]);
        }
        if (next == count) break;
        // Only the best capacity - 1 rows can survive the next batch.
        retained = n - drop;
        words.setRange(0, retained * 3, words, drop * 3);
      }
      return removed;
    } finally {
      malloc.free(buffer);
    }
  }

  static final _nativeReceived = _bindReceived();
  static bool get nativeReceived => _nativeReceived != null;

  static _Received? _bindReceived() {
    const symbol = 'conest_sync_queue_received_v1';
    final lib = _library;
    if (lib == null || !lib.providesSymbol(symbol)) return null;
    final call = lib.lookupFunction<_ReceivedNative, _Received>(
      symbol,
      isLeaf: true,
    );
    final lengths = malloc<Uint32>(4);
    try {
      lengths.asTypedList(4).setAll(0, [2, 4, 1, 1]);
      if (call(nullptr, 1, 1, 1, 10, 0) != -1 ||
          call(nullptr, 0, 1, 1, 1, 0) != 0 ||
          call(lengths, 4, 1, 0, 9, 0) != -1 ||
          call(lengths, 4, 1, 5, 6, 0) != 1 ||
          call(lengths, 4, 1, 5, 7, 0) != 2 ||
          call(lengths, 4, 1, 2, 9, 0) != 1 ||
          call(lengths, 4, 1, 5, 7, 1) != -1 ||
          call(lengths, 4, 1, 5, 9, 1) != 4) {
        throw StateError('Received queue ABI mismatch');
      }
    } finally {
      malloc.free(lengths);
    }
    return call;
  }

  /// Number of newest existing singleton messages that can stay after
  /// admission. A null result refuses the incoming row without any eviction.
  /// Only lengths cross the boundary, starting at the newest pending row.
  static int? keepReceived({
    required int count,
    required int incoming,
    required int capacity,
    required int characters,
    required int Function(int) lengthAt,
    bool replay = false,
  }) {
    if (count < 0 ||
        incoming < 0 ||
        incoming > 0xffffffff ||
        characters < 0 ||
        characters > 0xffffffff ||
        capacity < 0 ||
        capacity > _batch) {
      return null;
    }
    final n = count < capacity ? count : capacity;
    final call = _nativeReceived;
    if (call == null) {
      // Older libraries lack the received-message planner.
      if (capacity == 0 || incoming == 0 || incoming > characters) return null;
      var left = characters - incoming;
      for (var k = 0; k < n; k++) {
        if (k == capacity - 1) return replay ? null : k;
        final size = lengthAt(count - 1 - k);
        if (size < 0 || size > 0xffffffff) return null;
        if (size > left) return replay ? null : k;
        left -= size;
      }
      return n;
    }
    final lengths = n == 0 ? nullptr.cast<Uint32>() : malloc<Uint32>(n);
    try {
      if (n > 0) {
        final words = lengths.asTypedList(n);
        for (var k = 0; k < n; k++) {
          final size = lengthAt(count - 1 - k);
          if (size < 0 || size > 0xffffffff) return null;
          words[k] = size;
        }
      }
      final keep = call(
        lengths,
        n,
        incoming,
        capacity,
        characters,
        replay ? 1 : 0,
      );
      if (keep == -1) return null;
      if (keep < 0 ||
          keep > n ||
          keep >= capacity ||
          (replay && keep != count)) {
        throw StateError('Invalid received queue decision');
      }
      return keep;
    } finally {
      if (n > 0) malloc.free(lengths);
    }
  }

  // A null event represents an opaque or mixed historical envelope.
  // Cache only the 121 possible decisions, never the underlying keys.
  static SyncQueueSlot slot(Map<String, Object?>? event) {
    final type = event?['type'];
    final kind = switch (type) {
      'sent' => 1,
      'rx' => 2,
      'seen' => 3,
      'have' => 4,
      'have_q' => 5,
      'contact_pull_v1' => 6,
      'contact_page_v1' => 7,
      'read' => 8,
      'group_state' => 9,
      'digest' => 10,
      'reach' => 11,
      'settings' => 12,
      'state' => 13,
      'group_message' => 14,
      _ => 0,
    };
    final chat = event?['chat'];
    final id = event?['id'];
    final to = event?['to'];
    bool present(Object? value) => value is String && value.isNotEmpty;
    final single = type is String && (chat == null || present(chat));
    final fields =
        (present(chat) ? 1 : 0) | (present(id) ? 2 : 0) | (present(to) ? 4 : 0);
    final index = single ? kind * 8 + fields : 120;
    final bits = _slots[index] ??= _slot(kind, fields, single);
    return (
      priority: bits >> 4,
      key: bits & 8 == 0
          ? null
          : (
              type: type as String,
              chat: bits & 1 == 0 ? null : chat as String,
              id: bits & 2 == 0 ? null : id as String,
              to: bits & 4 == 0 ? null : to as String,
            ),
    );
  }

  static int _slot(int kind, int fields, bool single) {
    final plan = _nativeSlot;
    if (plan != null) {
      final result = plan(kind, fields, single ? 1 : 0);
      if (result < 0 ||
          result > 32 ||
          result & 7 & ~fields != 0 ||
          (!single && result != 32)) {
        throw StateError('Invalid sync queue slot');
      }
      return result;
    }
    if (!single) return 32;
    final priority = switch (kind) {
      1 || 2 => 32,
      3 || 4 || 5 => 0,
      _ => 16,
    };
    final required = switch (kind) {
      8 || 9 => 1,
      13 || 14 => 3,
      _ when fields & 1 != 0 => null,
      6 || 7 => 4,
      10 || 11 || 12 => 0,
      4 || 5 => 2,
      _ => null,
    };
    return required == null || fields & required != required
        ? priority
        : priority | 8 | required;
  }

  static SyncOutbox plan(
    Object? type, {
    Duration age = Duration.zero,
    int attempts = 0,
  }) {
    final kind = switch (type) {
      null => _Kind.unknown,
      'history_req' => _Kind.request,
      'history_page' => _Kind.page,
      'digest' => _Kind.digest,
      'history_wait' => _Kind.wait,
      'have' => _Kind.inventory,
      'have_q' => _Kind.query,
      'group_message' => _Kind.group,
      'tgx' => _Kind.telegram,
      _ => _Kind.control,
    };
    // Creation and every transport handoff only need the traffic/hold
    // policy. Reuse those immutable per-kind answers.
    if (age == Duration.zero && attempts == 0) {
      return _immediate[kind.index] ??= _plan(kind, 0, 0);
    }
    return _plan(kind, age.inMicroseconds, attempts < 0 ? 0 : attempts);
  }

  static SyncOutbox _plan(_Kind kind, int age, int attempts) {
    final native = _native;
    if (native == null) return _compatible(kind, age, attempts);
    final bits = native(kind.index, age, attempts);
    if (bits < 0 ||
        bits & 3 == 3 ||
        (bits >> 4) & 3 == 3 ||
        bits >> 7 < 5 ||
        bits >> 7 > 1800) {
      throw StateError('Invalid sync outbox decision');
    }
    return SyncOutbox._(bits);
  }

  // Compatibility with a library built before the queue planner.
  static SyncOutbox _compatible(_Kind kind, int age, int attempts) {
    final traffic = switch (kind) {
      _Kind.page ||
      _Kind.digest ||
      _Kind.request ||
      _Kind.unknown => SyncTraffic.bulk,
      _Kind.inventory || _Kind.query => SyncTraffic.files,
      _ => SyncTraffic.live,
    };
    final drop = kind == _Kind.page || traffic == SyncTraffic.files;
    final bulky = drop || kind == _Kind.group || kind == _Kind.telegram;
    final resume = kind == _Kind.wait
        ? SyncResume.discard
        : age > Duration.microsecondsPerHour
        ? SyncResume.renew
        : SyncResume.keep;
    final delay = attempts <= 1 ? 5 : 15 * (attempts - 29).clamp(1, 120);
    final expired = age > 14 * Duration.microsecondsPerDay;
    return SyncOutbox._(
      traffic.index |
          (drop ? 4 : 0) |
          (bulky ? 8 : 0) |
          resume.index << 4 |
          (expired ? 64 : 0) |
          delay << 7,
    );
  }
}

import 'dart:ffi';
import 'dart:math' show min;

import 'package:ffi/ffi.dart';

import 'models.dart' show PendingAckDelivery, PendingAckKind;
import 'native_library.dart' show conestNativeLibraryCandidates;

export 'conversation_parked_plan.dart'
    show ParkedAction, parkedAction, retainParked;
export 'conversation_membership_plan.dart'
    show
        MembershipAction,
        planMembershipRetry,
        changeMembershipTicket,
        GroupDeparture,
        groupDeparture,
        GroupAccess,
        groupAccess;
export 'conversation_read_through.dart' show ReadThrough;
export 'conversation_read_queue.dart' show ReadRecipient, planReadQueue;
export 'conversation_retry_plan.dart'
    show
        TextRetry,
        DuplicateReceipt,
        planTextRetry,
        textRetryDue,
        planDuplicateReceipt;
export 'conversation_retry_index.dart'
    show TextRetryIndex, indexTextRetries, TextRetryPass;
export 'conversation_retry.dart'
    show
        RetryAction,
        RetryKind,
        planRetry,
        ReceiptBatch,
        ReceiptOutcome,
        finishReceipt;

typedef _Native = Int64 Function(Int64, Int64, Int64, Int64, Int64, Int64);
typedef _Select = int Function(int, int, int, int, int, int);
typedef _OutboxNative = Int32 Function(Pointer<Uint16>, UintPtr, Uint32, Uint8);
typedef _Outbox = int Function(Pointer<Uint16>, int, int, int);

/// One synchronous observation of a scoped queue. The controller owns
/// retry tickets, active attempts, recovery permits and diagnostics.
typedef ReceiptPass = ({
  bool resting,
  bool all,
  ({bool due, bool recovery, bool held}) Function(PendingAckDelivery) status,
  void Function(PendingAckDelivery, bool defer) onRest,
});

/// One envelope per decision. The owner keeps the queue, live permissions,
/// in-flight entries and retry timers. Only flags and anonymous urgent
/// slots cross the ABI. Supply receipts for exactly one peer and chat.
abstract final class ReceiptCore {
  static final _native = _load();
  static bool get isNative => _native != null;
  static final _outbox = _loadOutbox();
  static bool get nativeOutboxAvailable => _outbox != null;

  static _Outbox? _loadOutbox() {
    const symbol = 'conest_conversation_outbox_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final call = library.lookupFunction<_OutboxNative, _Outbox>(symbol);
      final ptr = malloc<Uint16>(5);
      try {
        final rows = ptr.asTypedList(5);
        rows.setAll(0, [2, 66, 4098, 4099, 18]);
        if (call(ptr, 5, 32, 1) != 1 || rows.join() != '01000') {
          throw StateError('Receipt priority ABI mismatch.');
        }
        rows.setAll(0, [2, 8, 4, 0, 18]);
        if (call(ptr, 5, 32, 3) != 2 ||
            rows.join() != '31122' ||
            call(nullptr, 1, 1, 1) != -1) {
          throw StateError('Receipt retry ABI mismatch.');
        }
      } finally {
        malloc.free(ptr);
      }
      return call;
    }
    return null;
  }

  static _Select? _load() {
    const symbol = 'conest_receipt_next_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(symbol)) return null;
      final select = library.lookupFunction<_Native, _Select>(
        symbol,
        isLeaf: true,
      );
      if (select(64, 63, -1, 0x7fffffffffffffff, 1, 32) != 5 ||
          select(64, 64, -1, -1, 1, 32) != 6 ||
          select(80, 0, 0, 0, 1, 32) != 131 ||
          select(80, 0, 0, 0, 0, 32) != 7 ||
          select(1, 0, 0, 1, 0, 32) != -1) {
        throw StateError('Receipt selector ABI mismatch.');
      }
      return select;
    }
    return null;
  }

  static List<PendingAckDelivery> next(
    List<PendingAckDelivery> rows, {
    required Set<String> urgentKeys,
    required bool batched,
    required int batchLimit,
    ReceiptPass? pass,
  }) {
    if (rows.isEmpty) return const [];
    RangeError.checkValueInInterval(batchLimit, 1, 0xffffffff, 'batchLimit');
    final first = rows.first;
    final slots = <String, int>{};
    if (urgentKeys.isNotEmpty) {
      final prefix = '${first.targetDeviceId}|';
      for (final key in urgentKeys) {
        if (key.startsWith(prefix)) {
          slots[key.substring(prefix.length)] = slots.length + 1;
        }
      }
    }
    void validate(PendingAckDelivery entry) {
      if (entry.targetDeviceId != first.targetDeviceId ||
          entry.conversationId != first.conversationId ||
          entry.kind.carriesEnvelope) {
        throw ArgumentError('Expected receipts for one peer and chat.');
      }
    }

    final call = _outbox;
    // The active controller holds at most 64 distinct urgent IDs per
    // peer. Legacy callers with larger key sets retain their old ordering.
    if (call == null || slots.length > 64) {
      rows.forEach(validate);
      final fresh = pass == null ? rows : _eligible(rows, pass);
      if (fresh.isEmpty || pass?.all == true) return fresh;
      return _legacy(fresh, slots, batched, batchLimit);
    }
    final ptr = malloc<Uint16>(rows.length);
    try {
      final facts = ptr.asTypedList(rows.length);
      for (var i = 0; i < rows.length; i++) {
        final entry = rows[i];
        validate(entry);
        final status = pass?.status(entry);
        final slot = slots.isEmpty
            ? 0
            : slots[entry.acknowledgedMessageId] ?? 0;
        facts[i] =
            (entry.kind == PendingAckKind.read ? 1 : 0) |
            (pass == null || entry.attempts <= 1 ? 2 : 0) |
            (status?.due == true ? 4 : 0) |
            (status?.recovery == true ? 8 : 0) |
            (pass != null && entry.requiresPeerUpdate ? 16 : 0) |
            (status?.held == true ? 32 : 0) |
            (slot << 6);
      }
      final flags =
          (batched ? 1 : 0) |
          (pass?.resting == true ? 2 : 0) |
          (pass?.all == true ? 4 : 0);
      final count = call(ptr, rows.length, batchLimit, flags);
      if (count < 0 ||
          count > rows.length ||
          (pass?.all != true && count > (batched ? batchLimit : 1))) {
        throw StateError('Invalid receipt batch size.');
      }
      final selected = <PendingAckDelivery>[];
      for (var i = 0; i < rows.length; i++) {
        switch (facts[i]) {
          case 0:
            continue;
          case 1:
            selected.add(rows[i]);
          case 2 || 3 when pass != null && pass.resting:
            pass.onRest(rows[i], facts[i] == 3);
          default:
            throw StateError('Invalid receipt action.');
        }
      }
      if (selected.length != count) {
        throw StateError('Inconsistent receipt selection.');
      }
      return selected;
    } finally {
      malloc.free(ptr);
    }
  }

  // Compatibility for the count-only ABI, which needs prefiltered rows.
  static List<PendingAckDelivery> _eligible(
    List<PendingAckDelivery> rows,
    ReceiptPass pass,
  ) => rows
      .where((entry) {
        final status = pass.status(entry);
        if (pass.resting && !status.due && !status.recovery) {
          pass.onRest(entry, entry.attempts <= 1 && !entry.requiresPeerUpdate);
        }
        return !entry.requiresPeerUpdate &&
            !status.held &&
            (status.due ||
                (pass.resting ? status.recovery : entry.attempts <= 1));
      })
      .toList(growable: false);

  static List<PendingAckDelivery> _legacy(
    List<PendingAckDelivery> fresh,
    Map<String, int> slots,
    bool batched,
    int batchLimit,
  ) {
    PendingAckDelivery? firstRead;
    Set<String>? readIds;
    List<PendingAckDelivery>? urgent;
    var reads = 0;
    for (final entry in fresh) {
      if (entry.kind == PendingAckKind.read) {
        reads++;
        firstRead ??= entry;
        if (slots.isNotEmpty) {
          (readIds ??= {}).add(entry.acknowledgedMessageId);
        }
      } else if (slots.containsKey(entry.acknowledgedMessageId)) {
        (urgent ??= []).add(entry);
      }
    }

    // The controller bounds urgent keys to 64 per peer. A legacy snapshot
    // with duplicate rows can exceed that bound. Preserve its ordering and
    // semantics without truncating the tail or shifting by its ordinal.
    final priority = urgent ?? const <PendingAckDelivery>[];
    var mask = 0;
    var covered = 0;
    var overlaps = 0;
    for (var i = 0; i < priority.length; i++) {
      final bit = i < 64 ? 1 << i : 0;
      mask |= bit;
      if (readIds?.contains(priority[i].acknowledgedMessageId) == true) {
        covered |= bit;
        overlaps++;
      }
    }
    final native = _native;
    final capacity = batched ? batchLimit : 1;
    final int result;
    if (native != null && priority.length <= 64 && overlaps <= reads) {
      result = native(
        fresh.length - reads,
        reads,
        mask,
        covered,
        batched ? 1 : 0,
        batchLimit,
      );
    } else {
      final waiting = priority.length - overlaps;
      result = waiting > 0
          ? (min(capacity, waiting) << 2) | 1
          : firstRead != null
          ? 6
          : (min(capacity, fresh.length) << 2) | 3;
    }

    final count = result >> 2;
    if (count < 1 || count > capacity || count > fresh.length) {
      throw StateError('Invalid receipt batch size.');
    }
    switch (result & 3) {
      case 1 when count <= priority.length - overlaps:
        if (overlaps != 0) {
          priority.removeWhere(
            (e) => readIds!.contains(e.acknowledgedMessageId),
          );
        }
        return count == priority.length ? priority : priority.sublist(0, count);
      case 2
          when firstRead != null && count == 1 && priority.length == overlaps:
        return [firstRead];
      case 3 when reads == 0 && priority.isEmpty:
        return count == fresh.length ? fresh : fresh.sublist(0, count);
      default:
        throw StateError('Invalid receipt selection.');
    }
  }
}

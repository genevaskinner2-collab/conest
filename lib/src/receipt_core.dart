import 'dart:ffi';
import 'dart:math' show min;

import 'models.dart' show PendingAckDelivery, PendingAckKind;
import 'native_library.dart' show conestNativeLibraryCandidates;

export 'conversation_parked_plan.dart' show ParkedAction, parkedAction;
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
export 'conversation_retry_plan.dart'
    show TextRetry, DuplicateReceipt, planTextRetry, planDuplicateReceipt;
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

/// One envelope per decision. The owner keeps the queue, live permissions,
/// in-flight entries and retry timers. Only counts and coverage bits cross
/// the ABI. A caller must supply eligible receipts for one peer and chat.
abstract final class ReceiptCore {
  static final _native = _load();
  static bool get isNative => _native != null;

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
    List<PendingAckDelivery> fresh, {
    required Set<String> urgentKeys,
    required bool batched,
    required int batchLimit,
  }) {
    if (fresh.isEmpty) return const [];
    RangeError.checkValueInInterval(batchLimit, 1, 0xffffffff, 'batchLimit');
    final first = fresh.first;
    PendingAckDelivery? firstRead;
    Set<String>? readIds;
    List<PendingAckDelivery>? urgent;
    var reads = 0;
    for (final entry in fresh) {
      if (entry.targetDeviceId != first.targetDeviceId ||
          entry.conversationId != first.conversationId ||
          entry.kind.carriesEnvelope) {
        throw ArgumentError('Expected receipts for one peer and chat.');
      }
      if (entry.kind == PendingAckKind.read) {
        reads++;
        firstRead ??= entry;
        if (urgentKeys.isNotEmpty) {
          (readIds ??= {}).add(entry.acknowledgedMessageId);
        }
      } else if (urgentKeys.isNotEmpty &&
          urgentKeys.contains(
            '${entry.targetDeviceId}|${entry.acknowledgedMessageId}',
          )) {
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

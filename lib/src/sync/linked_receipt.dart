import 'dart:ffi';

import '../native_library.dart' show conestNativeLibraryCandidates;

typedef _Native = Int64 Function(Int64, Int64, Int64);
typedef _Plan = int Function(int, int, int);

enum LinkedReceipt { announce, delivered, read }

enum ReceiptUpdate { ignore, announce, deliver, read, deliverAndRead }

/// Live identity and file proof checks stay with the authenticated caller.
/// A read may confirm an exact file before advancing preceding messages.
final class LinkedReceiptPolicy {
  static final _plan = _load();
  static bool get isNative => _plan != null;

  static _Plan? _load() {
    const name = 'conest_sync_linked_receipt_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(name)) return null;
      final call = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
      if (call(0, 3, 93) != ReceiptUpdate.announce.index ||
          call(2, 2, 237) != ReceiptUpdate.deliverAndRead.index ||
          call(2, 2, 493) != ReceiptUpdate.ignore.index ||
          call(2, 7, 5) != -1) {
        throw StateError('Linked receipt ABI mismatch');
      }
      return call;
    }
    return null;
  }

  static ReceiptUpdate decide(
    LinkedReceipt event,
    int state, {
    required bool outbound,
    required bool deleted,
    required bool exact,
    required bool completion,
    required bool localOrigin,
    required bool siblingOrigin,
    required bool recipient,
    required bool shared,
    required bool transferring,
  }) {
    final native = _plan;
    if (native != null) {
      final fields =
          (outbound ? 1 : 0) |
          (deleted ? 2 : 0) |
          (exact ? 4 : 0) |
          (completion ? 8 : 0) |
          (localOrigin ? 16 : 0) |
          (siblingOrigin ? 32 : 0) |
          (recipient ? 64 : 0) |
          (shared ? 128 : 0) |
          (transferring ? 256 : 0);
      final result = native(event.index, state, fields);
      return result < 0 || result >= ReceiptUpdate.values.length
          ? ReceiptUpdate.ignore
          : ReceiptUpdate.values[result];
    }
    // Libraries predating the sibling policy still require the same proof.
    if (!outbound ||
        deleted ||
        !exact ||
        state < 0 ||
        state > 6 ||
        (completion && (!recipient || transferring))) {
      return ReceiptUpdate.ignore;
    }
    if (event == LinkedReceipt.announce) {
      return completion && localOrigin && (state == 3 || state == 4)
          ? ReceiptUpdate.announce
          : ReceiptUpdate.ignore;
    }
    if (completion &&
        (!siblingOrigin || localOrigin || !shared || state >= 5)) {
      return ReceiptUpdate.ignore;
    }
    if (event == LinkedReceipt.delivered) {
      return state < 3 ? ReceiptUpdate.deliver : ReceiptUpdate.ignore;
    }
    return completion && state < 3
        ? ReceiptUpdate.deliverAndRead
        : ReceiptUpdate.read;
  }
}

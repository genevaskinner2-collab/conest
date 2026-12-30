import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

enum CanceledParent {
  missing,
  ambiguous,
  preserve,
  remove,
  caption,
  cancelOutbound,
}

typedef _Native = Int32 Function(Uint8, Uint64, Uint8);
typedef _Call = int Function(int, int, int);
final _native = _load();
bool get nativeConversationAttachmentCancelAvailable => _native != null;

_Call? _load() {
  const symbol = 'conest_conversation_attachment_cancel_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol, isLeaf: true);
    if (call(0, 7, 1) != 3 ||
        call(1, 15, 1) != 5 ||
        call(2, 7, 1) != 1 ||
        call(0, 39 << 48, 7) != 52 ||
        call(0, 0, 8) != -1) {
      throw StateError('Attachment cancellation ABI mismatch.');
    }
    return call;
  }
  return null;
}

int canceledParentClaim({
  required bool file,
  required bool author,
  required bool recipient,
  required bool outbound,
  required bool deleted,
  required bool caption,
  required bool settled,
  required bool canceled,
}) =>
    (file ? 1 : 0) |
    (author ? 2 : 0) |
    (recipient ? 4 : 0) |
    (outbound ? 8 : 0) |
    (deleted ? 16 : 0) |
    (caption ? 32 : 0) |
    (settled ? 64 : 0) |
    (canceled ? 128 : 0);

/// Only candidates with the same message ID enter the bounded pages.
/// A second exact match, even on a later page, invalidates the first.
({CanceledParent action, int ordinal, bool duplicate}) canceledParent(
  Iterable<int> candidates, {
  required bool outbound,
  required int Function(int) claim,
}) {
  final call = _native;
  final slots = <int>[];
  var total = 0;
  var ordinal = -1;
  var action = CanceledParent.missing;
  final iterator = candidates.iterator;
  while (iterator.moveNext()) {
    slots.clear();
    var rows = 0;
    do {
      final index = iterator.current;
      final value = claim(index);
      if (value < 0 || value > 255) {
        throw StateError('Invalid cancellation candidate.');
      }
      rows |= value << (8 * slots.length);
      slots.add(index);
    } while (slots.length < 7 && iterator.moveNext());
    total += slots.length;
    final bits = (outbound ? 1 : 0) | (ordinal >= 0 ? 2 : 0);
    final plan = call != null
        ? call(bits, rows, slots.length)
        : _legacySelection(bits, rows, slots.length);
    if (plan < 0 ||
        plan & 7 >= CanceledParent.values.length ||
        plan >> 3 >= slots.length) {
      throw StateError('Invalid attachment cancellation selection.');
    }
    if (plan == 0) continue;
    action = CanceledParent.values[plan & 7];
    if (action == CanceledParent.ambiguous) {
      ordinal = -1;
      break;
    }
    ordinal = slots[plan >> 3];
  }
  return (action: action, ordinal: ordinal, duplicate: total > 1);
}

// For libraries without the attachment cancellation projection.
int _legacySelection(int bits, int rows, int count) {
  var plan = 0;
  for (var i = 0; i < count; i++) {
    final row = (rows >> (8 * i)) & 255;
    if (row & 7 != 7 || (row & 8 != 0) != bits.isOdd) continue;
    if (plan != 0 || bits & 2 != 0) return CanceledParent.ambiguous.index;
    final action = row & (16 | 64 | 128) != 0
        ? CanceledParent.preserve
        : bits.isOdd
        ? CanceledParent.cancelOutbound
        : row & 32 != 0
        ? CanceledParent.caption
        : CanceledParent.remove;
    plan = (i << 3) | action.index;
  }
  return plan;
}

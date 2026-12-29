import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;
import 'conversation_receipts.dart' show ReceiptState;

enum ReceiptAction { reject, control, priorOnly, record }

typedef _AdmitNative = Int32 Function(Uint8, Uint8);
typedef _Admit = int Function(int, int);
final _admit = _load();

_Admit? _load() {
  const name = 'conest_conversation_admit_receipt_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_AdmitNative, _Admit>(
      name,
      isLeaf: true,
    );
    if (call(10, 7) != ReceiptAction.control.index ||
        call(58, 0) != ReceiptAction.record.index ||
        call(50, 0) != ReceiptAction.reject.index ||
        call(126, 0) != ReceiptAction.priorOnly.index) {
      throw StateError('Conversation receipt admission ABI mismatch.');
    }
    return call;
  }
  return null;
}

/// Classify a decrypted receipt before transport confirmation, route traces
/// or durable message state change. A missing group member state never
/// grants permission to acknowledge a message sent before joining.
ReceiptAction admitReceipt({
  required bool group,
  required bool primary,
  required bool read,
  required bool bound,
  required bool known,
  required bool outbound,
  required bool file,
  required ReceiptState? state,
}) {
  final admit = _admit;
  if (admit != null) {
    final flags =
        (group ? 1 : 0) |
        (primary ? 2 : 0) |
        (read ? 4 : 0) |
        (bound ? 8 : 0) |
        (known ? 16 : 0) |
        (outbound ? 32 : 0) |
        (file ? 64 : 0);
    return ReceiptAction.values[admit(flags, state?.index ?? 7)];
  }
  if (read && !primary) return ReceiptAction.reject;
  if (!known) {
    return bound &&
            !group &&
            primary &&
            !read &&
            !file &&
            !outbound &&
            state == null
        ? ReceiptAction.control
        : ReceiptAction.reject;
  }
  if (!bound || !outbound || state == null) return ReceiptAction.reject;
  if (file) {
    if (!group && !read) return ReceiptAction.reject;
    final incomplete = group
        ? state == ReceiptState.pending ||
              state == ReceiptState.local ||
              state == ReceiptState.relayed
        : state != ReceiptState.delivered && state != ReceiptState.read;
    if (read && incomplete) return ReceiptAction.priorOnly;
  }
  return ReceiptAction.record;
}

/// Preserve the deployed header-first layout. The wire cap applies to
/// inspected additional entries including malformed and duplicate ones.
Iterable<String> receiptTargets({
  required Object? header,
  required Object? receipt,
  required Object? primary,
  required Object? named,
}) {
  if ((receipt != 'delivered' && receipt != 'read') ||
      primary is! String ||
      primary.isEmpty ||
      primary != header) {
    return const [];
  }
  final targets = <String>{primary};
  if (receipt == 'delivered' && named is List) {
    for (final id in named.take(64)) {
      if (id is String && id.isNotEmpty && id.length <= 160) targets.add(id);
    }
  }
  return targets;
}

import 'dart:ffi';

import 'conversation_receipts.dart' show ReceiptState;
import 'native_library.dart' show conestNativeLibraryCandidates;

enum PlainMatrixStage { offer, handoff, complete, failed }

enum PlainMatrixAction { refuse, claim, dispatch, relayed, retain, release }

typedef _Native = Int32 Function(Uint8, Uint8, Uint8);
typedef _Call = int Function(int, int, int);
final _native = _load();

_Call? _load() {
  const name = 'conest_plain_matrix_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Call>(name, isLeaf: true);
    if (call(0, 0, 39) != 1 ||
        call(1, 0, 63) != 2 ||
        call(2, 0, 62) != 0 ||
        call(2, 4, 63) != 4 ||
        call(3, 0, 25) != 5 ||
        call(1, 7, 63) != -1) {
      throw StateError('Plain Matrix handoff ABI mismatch.');
    }
    return call;
  }
  return null;
}

PlainMatrixAction plainMatrixAction(
  PlainMatrixStage stage,
  ReceiptState state, {
  required bool owned,
  required bool text,
  required bool linked,
  required bool busy,
  required bool plain,
  required bool unchanged,
}) {
  final native = _native;
  if (native != null) {
    final flags =
        (owned ? 1 : 0) |
        (text ? 2 : 0) |
        (linked ? 4 : 0) |
        (busy ? 8 : 0) |
        (plain ? 16 : 0) |
        (unchanged ? 32 : 0);
    return PlainMatrixAction.values[native(stage.index, state.index, flags)];
  }
  final claimed = owned && busy && plain;
  final ready =
      owned && text && linked && unchanged && state == ReceiptState.pending;
  return switch (stage) {
    PlainMatrixStage.offer when ready && !plain && !busy =>
      PlainMatrixAction.claim,
    PlainMatrixStage.handoff when ready && claimed =>
      PlainMatrixAction.dispatch,
    PlainMatrixStage.complete
        when claimed && text && unchanged && state == ReceiptState.pending =>
      PlainMatrixAction.relayed,
    PlainMatrixStage.complete
        when claimed &&
            text &&
            unchanged &&
            state != ReceiptState.canceled &&
            state != ReceiptState.failed =>
      PlainMatrixAction.retain,
    PlainMatrixStage.failed when claimed && state == ReceiptState.pending =>
      PlainMatrixAction.release,
    _ => PlainMatrixAction.refuse,
  };
}

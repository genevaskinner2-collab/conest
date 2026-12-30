import 'dart:ffi';

import 'conversation_receipts.dart' show ReceiptState;
import 'native_library.dart' show conestNativeLibraryCandidates;

enum TextRetry { hold, send, assist }

enum DuplicateReceipt { hold, send, pending, defer, saver }

typedef _TextNative = Int32 Function(Uint8, Int64, Int64, Uint8);
typedef _Text = int Function(int, int, int, int);
typedef _ReceiptNative = Int32 Function(Int64, Int64, Uint8);
typedef _Receipt = int Function(int, int, int);
typedef _Calls = ({_Text text, _Receipt receipt});
final _calls = _load();

_Calls? _load() {
  const text = 'conest_text_retry_v1';
  const receipt = 'conest_duplicate_receipt_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(text) || !library.providesSymbol(receipt)) {
      return null;
    }
    final calls = (
      text: library.lookupFunction<_TextNative, _Text>(text, isLeaf: true),
      receipt: library.lookupFunction<_ReceiptNative, _Receipt>(
        receipt,
        isLeaf: true,
      ),
    );
    if (calls.text(0, 0, 4999999, 0) != 0 ||
        calls.text(2, 1, 8000000, 1) != 1 ||
        calls.text(3, 0, 0, 2) != 2 ||
        calls.receipt(0, 1, 15) != 2 ||
        calls.receipt(0, 0, 23) != 4 ||
        calls.receipt(0, 256, 23) != 1 ||
        calls.receipt(0, 257, 0) != -1) {
      throw StateError('Text retry ABI mismatch.');
    }
    return calls;
  }
  return null;
}

bool get nativeTextRetryAvailable => _calls != null;

TextRetry planTextRetry(
  ReceiptState state, {
  int attempts = 0,
  Duration elapsed = Duration.zero,
  bool handedOff = false,
  bool force = false,
}) {
  if (attempts < 0) return TextRetry.hold;
  final native = _calls;
  if (native != null) {
    final flags = (handedOff ? 1 : 0) | (force ? 2 : 0);
    return TextRetry.values[native.text(
      state.index,
      attempts,
      elapsed.inMicroseconds,
      flags,
    )];
  }
  switch (state) {
    case ReceiptState.delivered:
    case ReceiptState.read:
      return TextRetry.assist;
    case ReceiptState.failed:
    case ReceiptState.canceled:
      return TextRetry.hold;
    default:
      final pending = state == ReceiptState.pending;
      final base = pending
          ? 5
          : handedOff && attempts <= 1
          ? 8
          : 15;
      final delay = (base << (attempts - 1).clamp(0, 6)).clamp(
        0,
        pending ? 60 : 300,
      );
      return force ||
              elapsed.inMicroseconds >= delay * Duration.microsecondsPerSecond
          ? TextRetry.send
          : TextRetry.hold;
  }
}

/// A handoff can shorten a wait. Consult the live route ledger only if
/// the same deadline would give a different result with that evidence.
bool textRetryDue(
  ReceiptState state, {
  required int attempts,
  required Duration elapsed,
  required bool force,
  required bool Function() handedOff,
}) {
  bool send(bool evidence) =>
      planTextRetry(
        state,
        attempts: attempts,
        elapsed: elapsed,
        force: force,
        handedOff: evidence,
      ) ==
      TextRetry.send;
  return send(false) || (send(true) && handedOff());
}

DuplicateReceipt planDuplicateReceipt({
  Duration? sinceLast,
  bool unreported = false,
  bool newCopy = false,
  bool pending = false,
  bool saver = false,
  int timers = 0,
}) {
  if (timers < 0 ||
      timers > 256 ||
      (pending && timers == 0) ||
      (newCopy && !unreported)) {
    return DuplicateReceipt.hold;
  }
  final native = _calls;
  if (native != null) {
    final flags =
        (sinceLast != null ? 1 : 0) |
        (unreported ? 2 : 0) |
        (newCopy ? 4 : 0) |
        (pending ? 8 : 0) |
        (saver ? 16 : 0);
    return DuplicateReceipt.values[native.receipt(
      sinceLast?.inMicroseconds ?? 0,
      timers,
      flags,
    )];
  }
  if (!unreported &&
      sinceLast != null &&
      sinceLast < const Duration(seconds: 10)) {
    return DuplicateReceipt.hold;
  }
  if (pending) return DuplicateReceipt.pending;
  if (!newCopy || timers == 256) return DuplicateReceipt.send;
  return saver ? DuplicateReceipt.saver : DuplicateReceipt.defer;
}

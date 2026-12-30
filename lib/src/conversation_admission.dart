import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;
import 'conversation_receipts.dart' show ReceiptState, conversationTransition;

enum ReceiptAction { reject, control, priorOnly, record }

typedef DeliveredFact = ({
  bool known,
  bool outbound,
  bool file,
  bool covered,
  ReceiptState? state,
});

enum ReceiptDelivery {
  reject,
  control,
  preserve,
  settle,
  delivered,
  read;

  bool get records => this != reject && this != control;
  bool get clearsAttempt => this == settle || this == delivered || this == read;
  ReceiptState? get state => switch (this) {
    delivered => ReceiptState.delivered,
    read => ReceiptState.read,
    _ => null,
  };
}

typedef _DeliveredNative = Int32 Function(Pointer<Uint8>, UintPtr, Uint8);
typedef _Delivered = int Function(Pointer<Uint8>, int, int);
final _delivered = _loadDeliveries();
bool get nativeConversationDeliveriesAvailable => _delivered != null;

_Delivered? _loadDeliveries() {
  const symbol = 'conest_conversation_deliveries_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_DeliveredNative, _Delivered>(
      symbol,
      isLeaf: true,
    );
    final rows = malloc<Uint8>(6);
    try {
      rows.asTypedList(6).setAll(0, [7, 7, 92, 28, 24, 88]);
      if (call(nullptr, 1, 0) != -1 ||
          call(rows, 6, 2) != 0 ||
          rows[0] != 1 ||
          rows[1] != 0 ||
          rows[2] != 2 ||
          rows[3] != 3 ||
          rows[4] != 4 ||
          rows[5] != 5) {
        throw StateError('Delivered receipt ABI mismatch.');
      }
    } finally {
      malloc.free(rows);
    }
    return call;
  }
  return null;
}

/// The first fact describes the authenticated primary target. Additional
/// IDs never confirm controls. A covered delivery may advance only its row.
List<ReceiptDelivery> deliveredBatch(
  List<DeliveredFact> rows, {
  required bool group,
  required bool bound,
}) {
  RangeError.checkValueInInterval(rows.length, 1, 65, 'receipt count');
  final call = _delivered;
  if (call == null) {
    // Older libraries use the same scalar admission and transition ABIs.
    return List.generate(rows.length, (i) {
      final row = rows[i];
      final action = admitReceipt(
        group: group,
        primary: i == 0,
        read: false,
        bound: bound,
        known: row.known,
        outbound: row.outbound,
        file: row.file,
        state: row.state,
      );
      if (action == ReceiptAction.control) return ReceiptDelivery.control;
      if (action != ReceiptAction.record) return ReceiptDelivery.reject;
      final through = !group && row.covered;
      final next = conversationTransition(
        row.state!,
        through ? ReceiptState.read : ReceiptState.delivered,
        through: through,
        group: group,
        file: group && row.file,
        covered: group && row.covered,
      );
      if (next == ReceiptState.read) return ReceiptDelivery.read;
      if (next == ReceiptState.delivered) return ReceiptDelivery.delivered;
      return group || through
          ? ReceiptDelivery.preserve
          : ReceiptDelivery.settle;
    }, growable: false);
  }
  final data = malloc<Uint8>(rows.length);
  try {
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      data[i] =
          (row.state?.index ?? 7) |
          (row.known ? 8 : 0) |
          (row.outbound ? 16 : 0) |
          (row.file ? 32 : 0) |
          (row.covered ? 64 : 0);
    }
    if (call(data, rows.length, (group ? 1 : 0) | (bound ? 2 : 0)) != 0) {
      throw StateError('Invalid delivered receipt batch.');
    }
    return List.generate(
      rows.length,
      (i) => ReceiptDelivery.values[data[i]],
      growable: false,
    );
  } finally {
    malloc.free(data);
  }
}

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

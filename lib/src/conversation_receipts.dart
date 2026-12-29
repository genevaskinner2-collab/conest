import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _TransitionNative = Int32 Function(Uint8, Uint8, Uint8);
typedef _Transition = int Function(int, int, int);
typedef _AggregateNative = Int32 Function(Uint8);
typedef _Aggregate = int Function(int);
typedef _DeliveryNative =
    Int64 Function(Pointer<Uint8>, UintPtr, Int64, Int32, Int32);
typedef _Delivery = int Function(Pointer<Uint8>, int, int, int, int);

typedef _Bindings = ({
  _Transition transition,
  _Aggregate aggregate,
  _Delivery delivery,
});

const _batch = 512;
final _bindings = _load();

_Bindings? _load() {
  const transition = 'conest_conversation_transition_v1';
  const aggregate = 'conest_conversation_aggregate_v1';
  const delivery = 'conest_conversation_delivery_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(transition) ||
        !library.providesSymbol(aggregate) ||
        !library.providesSymbol(delivery)) {
      return null;
    }
    final calls = (
      transition: library.lookupFunction<_TransitionNative, _Transition>(
        transition,
        isLeaf: true,
      ),
      aggregate: library.lookupFunction<_AggregateNative, _Aggregate>(
        aggregate,
        isLeaf: true,
      ),
      delivery: library.lookupFunction<_DeliveryNative, _Delivery>(
        delivery,
        isLeaf: true,
      ),
    );
    if (calls.transition(0, 3, 17) != 4 ||
        calls.transition(4, 3, 0) != 7 ||
        calls.aggregate(32) != 6 ||
        calls.delivery(nullptr, 0, 0, -1, 24) != 1 << 32) {
      throw StateError('Conversation delivery ABI mismatch.');
    }
    return calls;
  }
  return null;
}

/// Stable wire order, independent of the UI enum's declaration order.
enum ReceiptState { pending, local, relayed, delivered, read, canceled, failed }

/// Null retains the old row, including its transport details.
ReceiptState? conversationTransition(
  ReceiptState current,
  ReceiptState requested, {
  bool group = false,
  bool through = false,
  bool other = false,
  bool file = false,
  bool covered = false,
}) {
  final native = _bindings;
  if (native != null) {
    final flags =
        (group ? 1 : 0) |
        (through ? 2 : 0) |
        (other ? 4 : 0) |
        (file ? 8 : 0) |
        (covered ? 16 : 0);
    final code = native.transition(current.index, requested.index, flags);
    return code == 7 ? null : ReceiptState.values[code];
  }
  // Libraries predating the receipt ABI follow the same deployed policy.
  final next = covered && requested == ReceiptState.delivered
      ? ReceiptState.read
      : requested;
  if (current == ReceiptState.read ||
      (through &&
          (current == ReceiptState.canceled ||
              current == ReceiptState.failed)) ||
      ((other || (file && requested == ReceiptState.read)) &&
          current != ReceiptState.delivered) ||
      (current == ReceiptState.delivered &&
          next != ReceiptState.delivered &&
          next != ReceiptState.read)) {
    return null;
  }
  return next;
}

/// Each supplied state represents one recipient account after device folding.
ReceiptState aggregateConversation(Iterable<ReceiptState> states) {
  var mask = 0;
  for (final state in states) {
    mask |= 1 << state.index;
  }
  final native = _bindings;
  if (native != null) return ReceiptState.values[native.aggregate(mask)];
  if (mask == 0) return ReceiptState.delivered;
  mask &= ~(1 << ReceiptState.canceled.index);
  if (mask == 0) return ReceiptState.failed;
  if (mask == 1 << ReceiptState.read.index) return ReceiptState.read;
  if (mask &
          ~((1 << ReceiptState.read.index) |
              (1 << ReceiptState.delivered.index)) ==
      0) {
    return ReceiptState.delivered;
  }
  for (final state in const [
    ReceiptState.pending,
    ReceiptState.relayed,
    ReceiptState.local,
  ]) {
    if (mask & (1 << state.index) != 0) return state;
  }
  return ReceiptState.pending;
}

typedef DeliveryTotals = ({int pending, int awaiting});

DeliveryTotals _unpack(int packed, int length) {
  final result = (pending: packed >> 32, awaiting: packed & 0xffffffff);
  if (packed < 0 || result.pending > length || result.awaiting > length) {
    throw StateError('Invalid native delivery totals.');
  }
  return result;
}

DeliveryTotals? countConversationDelivery<T>(
  List<T> rows,
  int Function(T) encode,
) {
  final native = _bindings;
  if (native == null || rows.isEmpty || rows.length > 0x7fffffff) return null;
  final capacity = rows.length.clamp(1, _batch);
  final input = calloc<Uint8>(capacity);
  try {
    final facts = input.asTypedList(capacity);
    var packed = 0;
    var size = 0;
    for (final row in rows) {
      facts[size++] = encode(row);
      if (size == capacity) {
        packed = native.delivery(input, size, packed, -1, -1);
        size = 0;
      }
    }
    if (size != 0) packed = native.delivery(input, size, packed, -1, -1);
    return _unpack(packed, rows.length);
  } finally {
    calloc.free(input);
  }
}

DeliveryTotals? changeConversationDelivery<T extends Object>(
  DeliveryTotals before,
  int length,
  T? removed,
  T added,
  int Function(T) encode,
) {
  final native = _bindings;
  if (native == null || length > 0x7fffffff) return null;
  final packed = native.delivery(
    nullptr,
    0,
    (before.pending << 32) | before.awaiting,
    removed == null ? -1 : encode(removed),
    encode(added),
  );
  return _unpack(packed, length);
}

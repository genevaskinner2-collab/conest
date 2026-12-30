import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _TransitionNative = Int32 Function(Uint8, Uint8, Uint8);
typedef _Transition = int Function(int, int, int);
typedef _AggregateNative = Int32 Function(Uint8);
typedef _Aggregate = int Function(int);
typedef _TraceNative = Int32 Function(Uint8, Uint8, Int64, Int64);
typedef _Trace = int Function(int, int, int, int);
typedef _ScopeNative = Int32 Function(Int64, Uint8);
typedef _Scope = int Function(int, int);
typedef _DeliveryNative =
    Int64 Function(Pointer<Uint8>, UintPtr, Int64, Int32, Int32);
typedef _Delivery = int Function(Pointer<Uint8>, int, int, int, int);
typedef _ReadRowsNative = Int32 Function(Pointer<Uint16>, UintPtr, Uint8);
typedef _ReadRows = int Function(Pointer<Uint16>, int, int);

typedef _Bindings = ({
  _Transition transition,
  _Aggregate aggregate,
  _Delivery delivery,
  _Scope? scope,
  _Trace? trace,
  _ReadRows? readRows,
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
    const name = 'conest_conversation_receipt_scope_v1';
    final scope = library.providesSymbol(name)
        ? library.lookupFunction<_ScopeNative, _Scope>(name, isLeaf: true)
        : null;
    if (scope != null &&
        (scope(63, 1) != 0 ||
            scope(64, 1) != 1 ||
            scope(64, 3) != 2 ||
            scope(131072, 7) != 1 ||
            scope(131073, 1) != 0 ||
            scope(64, 4) != -1)) {
      throw StateError('Receipt update ABI mismatch.');
    }
    const evidence = 'conest_conversation_route_trace_v1';
    final trace = library.providesSymbol(evidence)
        ? library.lookupFunction<_TraceNative, _Trace>(evidence, isLeaf: true)
        : null;
    if (trace != null &&
        (trace(3, 0, 10, 4) != 0 ||
            trace(0, 3, 0, 0) != 1 ||
            trace(0, 3, 10, 4) != 2 ||
            trace(0, 3, 10, 15) != 3 ||
            trace(3, 0, 10, 11) != 4 ||
            trace(4, 3, 10, 10) != -1)) {
      throw StateError('Route evidence ABI mismatch.');
    }
    const readName = 'conest_conversation_read_rows_v1';
    final readRows = library.providesSymbol(readName)
        ? library.lookupFunction<_ReadRowsNative, _ReadRows>(
            readName,
            isLeaf: true,
          )
        : null;
    if (readRows != null) {
      final page = malloc<Uint16>(6);
      try {
        page.asTypedList(6).setAll(0, [11, 0, 40, 56, 75, 107]);
        if (readRows(page, 6, 1) != 3 ||
            page[0] != 0 ||
            page[1] != 2 ||
            page[2] != 5 ||
            readRows(nullptr, 1, 0) != -1) {
          throw StateError('Read receipt page ABI mismatch.');
        }
      } finally {
        malloc.free(page);
      }
    }
    final calls = (
      readRows: readRows,
      trace: trace,
      scope: scope,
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

bool get nativeRouteTraceAvailable => _bindings?.trace != null;

({bool promote, int? bytes})? routeTraceChange(
  int prior,
  int mark,
  int? bytes,
  int? received,
) {
  final trace = _bindings?.trace;
  if (trace != null) {
    return switch (trace(prior, mark, bytes ?? 0, received ?? 0)) {
      0 => null,
      1 => (promote: true, bytes: null),
      2 => (promote: true, bytes: bytes),
      3 => (promote: true, bytes: received),
      4 => (promote: false, bytes: received),
      _ => throw StateError('Invalid route evidence.'),
    };
  }
  if (prior < 0 || prior > 3 || mark < 0 || mark > 3) {
    throw StateError('Invalid route evidence.');
  }
  final higher = (received ?? 0) > (bytes ?? 0);
  if (mark <= prior) return higher ? (promote: false, bytes: received) : null;
  final count = higher ? received : bytes;
  return (promote: true, bytes: (count ?? 0) > 0 ? count : null);
}

enum ReceiptScope { scan, indexed, through }

bool get nativeReceiptScopeAvailable => _bindings?.scope != null;

ReceiptScope receiptScope(
  int length, {
  required bool immutable,
  required bool through,
  required bool targetOnly,
}) {
  final scope = _bindings?.scope;
  if (scope != null) {
    final flags =
        (immutable ? 1 : 0) | (through ? 2 : 0) | (targetOnly ? 4 : 0);
    final decision = scope(length, flags);
    if (decision < 0) throw StateError('Invalid receipt scope.');
    return ReceiptScope.values[decision];
  }
  if (length < 0 || (targetOnly && !through)) {
    throw StateError('Invalid receipt scope.');
  }
  if (through && !targetOnly) return ReceiptScope.through;
  return immutable && length >= 64 && length <= 131072
      ? ReceiptScope.indexed
      : ReceiptScope.scan;
}

/// Stable wire order, independent of the UI enum's declaration order.
enum ReceiptState { pending, local, relayed, delivered, read, canceled, failed }

typedef ReceiptReadFact = ({
  ReceiptState state,
  bool target,
  bool later,
  bool file,
});
bool get nativeReadRowsAvailable => _bindings?.readRows != null;

/// A null fact denotes an inbound row or absent group recipient.
/// Return source ordinals, preserving duplicates and storage order.
List<int> selectReceiptReads<T>(
  List<T> rows, {
  required bool group,
  required ReceiptReadFact? Function(T) facts,
}) {
  final slots = <int>[];
  if (rows.isEmpty) return slots;
  final call = _bindings?.readRows;
  if (call == null) {
    // Older images expose only the per-row transition.
    for (var i = 0; i < rows.length; i++) {
      final fact = facts(rows[i]);
      if (fact == null || (fact.later && (!group || !fact.target))) continue;
      final next = conversationTransition(
        fact.state,
        ReceiptState.read,
        through: !group,
        group: group,
        other: !fact.target,
        file: fact.file,
      );
      if (next != null) slots.add(i);
    }
    return slots;
  }
  final length = rows.length;
  final capacity = length.clamp(1, _batch);
  final buffer = malloc<Uint16>(capacity);
  try {
    final words = buffer.asTypedList(capacity);
    for (var start = 0; start < length; start += capacity) {
      final size = (length - start).clamp(1, capacity);
      for (var i = 0; i < size; i++) {
        final fact = facts(rows[start + i]);
        words[i] = fact == null
            ? 0
            : fact.state.index |
                  8 |
                  (fact.file ? 16 : 0) |
                  (fact.target ? 32 : 0) |
                  (fact.later ? 64 : 0);
      }
      final count = call(buffer, size, group ? 1 : 0);
      if (count < 0 || count > size) {
        throw StateError('Invalid read receipt page size.');
      }
      var previous = -1;
      for (var i = 0; i < count; i++) {
        final slot = words[i];
        if (slot <= previous || slot >= size) {
          throw StateError('Invalid read receipt ordinal.');
        }
        previous = slot;
        slots.add(start + slot);
      }
    }
    return slots;
  } finally {
    malloc.free(buffer);
  }
}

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

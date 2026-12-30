import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef ReadRecipient = ({
  String device,
  String message,
  String chat,
  bool known,
  bool primary,
  bool linked,
});
typedef QueuedRead = ({String device, String message, String chat});
typedef ReadInsertion = ({int slot, bool sourceChat, bool replacing});
typedef ReadQueuePlan = ({List<int> retire, List<ReadInsertion> append});

typedef _Native = Int32 Function(Pointer<Uint32>, UintPtr, UintPtr, Uint8);
typedef _Call = int Function(Pointer<Uint32>, int, int, int);
const _batch = 512;
final _call = _load();
bool get nativeReadQueueAvailable => _call != null;

_Call? _load() {
  const symbol = 'conest_conversation_read_queue_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(symbol)) return null;
    final call = library.lookupFunction<_Native, _Call>(symbol);
    final data = malloc<Uint32>(7);
    try {
      // Primary at slot zero goes last. Only its linked device's own
      // conversation matches that sibling's queued read.
      data.asTypedList(7).setAll(0, [11, 13, 9, 1, 5, 6, 11]);
      if (call(data, 3, 4, 0) != 2 ||
          data[0] != 14 ||
          data[1] != 5 ||
          data[3] != 1 ||
          data[4] != 0 ||
          data[5] != 1 ||
          data[6] != 0 ||
          call(nullptr, 1, 0, 0) != -1) {
        throw StateError('Read receipt queue ABI mismatch.');
      }
    } finally {
      malloc.free(data);
    }
    return call;
  }
  return null;
}

/// One newest message per sender. The host resolves current contacts and
/// tests exact key equality. Only sender ordinals and equality bits cross
/// the ABI. Controls, deliveries and reads from other chats stay in place.
ReadQueuePlan planReadQueue<T>(
  List<ReadRecipient> recipients,
  List<T> pending, {
  required String conversation,
  required bool group,
  required QueuedRead? Function(T) read,
}) {
  if (recipients.isEmpty) return (retire: const [], append: const []);
  final count = recipients.length;
  if (count > 0x20000000) throw RangeError('Too many receipt senders.');
  final slots = <String, int>{};
  for (var i = 0; i < recipients.length; i++) {
    slots[recipients[i].device] = i;
  }
  if (slots.length != recipients.length) {
    throw ArgumentError('Expected one read target per sender.');
  }
  int previous(T item) {
    final key = read(item);
    if (key == null) return 0;
    final slot = slots[key.device];
    if (slot == null) return 0;
    final target = recipients[slot];
    if (key.message != target.message) return 0;
    return (slot << 2) |
        (key.chat == conversation ? 1 : 0) |
        (key.chat == target.chat ? 2 : 0);
  }

  final call = _call;
  if (call == null) return _legacy(recipients, pending, previous, group);
  final words = count + pending.length.clamp(0, _batch);
  final buffer = malloc<Uint32>(words);
  try {
    final data = buffer.asTypedList(words);
    for (var i = 0; i < count; i++) {
      final row = recipients[i];
      data[i] =
          (row.known ? 1 : 0) |
          (row.primary ? 2 : 0) |
          (row.linked ? 4 : 0) |
          (row.message.isNotEmpty ? 8 : 0);
    }
    // Keep only the sender table between chunks. An empty queue needs
    // one call too, to select the recipients of these first receipts.
    final retire = <int>[];
    var selected = 0;
    for (var start = 0; ; start += _batch) {
      final length = (pending.length - start).clamp(0, _batch);
      for (var i = 0; i < length; i++) {
        data[count + i] = previous(pending[start + i]);
      }
      final more = start + length < pending.length;
      final flags = (group ? 1 : 0) | (start != 0 ? 2 : 0) | (more ? 4 : 0);
      selected = call(buffer, count, length, flags);
      if (selected < 0 || selected > count || (more && selected != 0)) {
        throw StateError('Invalid read recipient count.');
      }
      for (var i = 0; i < length; i++) {
        final action = data[count + i];
        if (action > 1) throw StateError('Invalid queued read action.');
        if (action == 1) retire.add(start + i);
      }
      if (!more) break;
    }
    final append = <ReadInsertion>[];
    for (var i = 0; i < selected; i++) {
      final word = data[i];
      final slot = word >> 3;
      final route = word & 3;
      if (slot >= count || (route != 1 && route != 2)) {
        throw StateError('Invalid read recipient slot.');
      }
      append.add((
        slot: slot,
        sourceChat: route == 2,
        replacing: word & 4 != 0,
      ));
    }
    return (retire: retire, append: append);
  } finally {
    malloc.free(buffer);
  }
}

// Older images preserve the same contact binding and primary-last order.
ReadQueuePlan _legacy<T>(
  List<ReadRecipient> targets,
  List<T> pending,
  int Function(T) previous,
  bool group,
) {
  final routes = List<int>.filled(targets.length, 0);
  final order = <int>[];
  int? primary;
  for (final (i, row) in targets.indexed) {
    if (!row.known || row.message.isEmpty) continue;
    if (!group && row.primary) {
      if (primary != null) throw StateError('Multiple primary contacts.');
      primary = i;
      routes[i] = 1;
    } else if (group || row.linked) {
      routes[i] = group ? 1 : 2;
      order.add(i);
    }
  }
  if (primary != null) order.add(primary);
  final retire = <int>[];
  final replacing = <int>{};
  for (final (i, item) in pending.indexed) {
    final word = previous(item);
    final slot = word >> 2;
    if (word & routes[slot] == 0) continue;
    replacing.add(slot);
    retire.add(i);
  }
  return (
    retire: retire,
    append: [
      for (final slot in order)
        (
          slot: slot,
          sourceChat: routes[slot] == 2,
          replacing: replacing.contains(slot),
        ),
    ],
  );
}

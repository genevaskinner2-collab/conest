import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _OverlapNative = Uint32 Function(Uint8, Uint32, Uint32, Uint32, Uint32);
typedef _Overlap = int Function(int, int, int, int, int);

final _overlap = _load();
bool get nativeConversationFlightsAvailable => _overlap != null;

_Overlap? _load() {
  const name = 'conest_conversation_overlap_cost_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final cost = library.lookupFunction<_OverlapNative, _Overlap>(
      name,
      isLeaf: true,
    );
    if (cost(1, 0, 0, 0, 50) != 0 ||
        cost(2, 0, 0, 0, 50) != 0 ||
        cost(3, 0, 0, 0, 50) != 356 ||
        cost(3, 256, 0, 0, 50) != 0 ||
        cost(3, 256, 7, 0, 50) != 356 ||
        cost(3, 255, 8, 0, 50) != 0 ||
        cost(3, 1, 1, 4193948, 50) != 356 ||
        cost(3, 1, 1, 4193949, 50) != 0) {
      throw StateError('Envelope overlap ABI mismatch.');
    }
    return cost;
  }
  return null;
}

typedef EnvelopeScope = ({
  String sender,
  String account,
  String recipient,
  String conversation,
  String kind,
});

final class _Copies<T> {
  final values = <T>[];
  int bytes = 0;
}

/// The seen ledger still reserves the wire ID once. Additional copies
/// carry route evidence only for the exact sender and conversation. A
/// contending transport remains responsible for redelivery if the first
/// attempt failed or if a replay could not fit.
final class ConversationFlights<T> {
  final _active = <String, EnvelopeScope?>{};
  final _waiting = <String, _Copies<T>>{};
  bool _retired = false;
  int _batches = 0;
  int _bytes = 0;

  bool contains(String id) => _active.containsKey(id);

  bool begin(String id, EnvelopeScope? scope) {
    if (_retired || contains(id)) return false;
    _active[id] = scope;
    return true;
  }

  bool overlap(String id, EnvelopeScope scope, int units, T value) {
    if (_retired || units < 0 || units > 0xffffffff) return false;
    final same = _active[id] == scope;
    final message =
        scope.kind == 'direct_message' || scope.kind == 'group_message';
    final count = _waiting[id]?.values.length ?? 0;
    final native = _overlap;
    final int charge;
    if (native != null) {
      charge = native(
        (same ? 1 : 0) | (message ? 2 : 0),
        _batches,
        count,
        _bytes,
        units,
      );
      if (charge == 0) return false;
    } else {
      charge = units * 2 + 256;
      if (!same ||
          !message ||
          count >= 8 ||
          (count == 0 && _batches >= 256) ||
          _bytes + charge > 4 * 1024 * 1024) {
        return false;
      }
    }
    if (count == 0) _batches++;
    final copies = _waiting[id] ??= _Copies<T>();
    copies.values.add(value);
    copies.bytes += charge;
    _bytes += charge;
    return true;
  }

  /// Release the primary ID synchronously. A detached replay still holds
  /// its byte reservation until the last worker has finished with the list.
  Future<void>? finish(String id, Future<void> Function(T)? replay) {
    _active.remove(id);
    final copies = _waiting.remove(id);
    if (copies == null) return null;
    if (replay == null) {
      _release(copies);
      return null;
    }
    return _drain(copies, replay);
  }

  Future<void> _drain(
    _Copies<T> copies,
    Future<void> Function(T) replay,
  ) async {
    try {
      for (final item in copies.values) {
        if (_retired) return;
        try {
          await replay(item);
        } on Object {
          // A malformed copy cannot suppress later authenticated copies.
        }
      }
    } finally {
      _release(copies);
    }
  }

  void _release(_Copies<T> copies) {
    _batches--;
    _bytes -= copies.bytes;
    copies.values.clear();
  }

  void retire() {
    _retired = true;
    _active.clear();
    for (final copies in _waiting.values) {
      _release(copies);
    }
    _waiting.clear();
  }
}

typedef _IngressNative = Int64 Function(Uint64, Uint8);
typedef _Ingress = int Function(int, int);

final _ingress = _loadIngress();
bool get nativeConversationIngressAvailable => _ingress != null;

_Ingress? _loadIngress() {
  const name = 'conest_conversation_ingress_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final order = library.lookupFunction<_IngressNative, _Ingress>(
      name,
      isLeaf: true,
    );
    if (order(0, 0) != -1 ||
        order(22, 1) != -1 ||
        order(0, 13) != -1 ||
        order(0, 12) != 0xba9876543210 ||
        order(0x4d443005680b040, 12) != 0x22b570a2849163) {
      throw StateError('Envelope order ABI mismatch.');
    }
    return order;
  }
  return null;
}

// Stable wire-kind tags. Unrecognized kinds travel with messages.
int _tag(String kind) => switch (kind) {
  'contact_exchange' => 1,
  'ratchet_bundle' => 2,
  'ratchet_bulk_key' => 3,
  'route_update' => 4,
  'lan_lobby_message' => 5,
  'group_membership' => 6,
  'group_leave' => 7,
  'contact_remove' => 8,
  'message_edit' => 9,
  'message_delete' => 10,
  'message_reaction' => 11,
  'ack' => 12,
  'route_probe' => 13,
  'route_probe_reply' => 14,
  'debug_probe' => 15,
  'debug_probe_ack' => 16,
  'debug_two_way_message' => 17,
  'debug_two_way_reply' => 18,
  'debug_file_test_probe' => 19,
  'debug_file_test_probe_ack' => 20,
  'debug_file_test_result' => 21,
  _ => 0,
};

int _legacyIngress(int tags, int count) {
  var plan = 0;
  var shift = 0;
  for (var bucket = 0; bucket < 6; bucket++) {
    for (var slot = 0; slot < count; slot++) {
      final tag = (tags >> (5 * slot)) & 31;
      final rank = switch (tag) {
        1 => 0,
        2 => 1,
        0 => 4,
        <= 8 => 2,
        <= 11 => 5,
        _ => 3,
      };
      if (rank == bucket) {
        plan |= slot << shift;
        shift += 4;
        if (rank < 2) plan += 1 << (48 + rank * 4);
      }
    }
  }
  return plan;
}

/// Move setup ahead of the batch, then process session packets in stable
/// runs of twelve. Keeping the original positions of partial runs matters:
/// setup packets must not consume places in the skipped-message window.
List<T> orderIngress<T>(List<T> input, String Function(T) kind) {
  const width = 12;
  if (input.length < 2) return List.of(input);
  final planner = _ingress ?? _legacyIngress;
  final slots = List<int>.filled(width, 0);
  final ordered = <T>[];
  List<T>? contacts;
  List<T>? bundles;
  var count = 0;
  var tags = 0;
  var next = 0;
  while (next < input.length) {
    while (count < width && next < input.length) {
      slots[count] = next;
      tags |= _tag(kind(input[next])) << (5 * count);
      next++;
      count++;
    }
    final plan = planner(tags, count);
    if (plan < 0) throw StateError('Invalid ingress run.');
    final exchanges = (plan >> 48) & 15;
    final setup = exchanges + ((plan >> 52) & 15);
    var removed = 0;
    for (var i = 0; i < setup; i++) {
      final slot = (plan >> (i * 4)) & 15;
      removed |= 1 << slot;
      final packet = input[slots[slot]];
      if (i < exchanges) {
        (contacts ??= <T>[]).add(packet);
      } else {
        (bundles ??= <T>[]).add(packet);
      }
    }
    if (setup != 0 && setup < count && next < input.length) {
      var kept = 0;
      var carry = 0;
      for (var i = 0; i < count; i++) {
        if ((removed & (1 << i)) != 0) continue;
        slots[kept] = slots[i];
        carry |= ((tags >> (5 * i)) & 31) << (5 * kept);
        kept++;
      }
      tags = carry;
      count = kept;
      continue;
    }
    for (var i = setup; i < count; i++) {
      ordered.add(input[slots[(plan >> (i * 4)) & 15]]);
    }
    tags = 0;
    count = 0;
  }
  if (contacts == null && bundles == null) return ordered;
  return <T>[...?contacts, ...?bundles, ...ordered];
}

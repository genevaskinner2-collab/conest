import 'dart:ffi';

import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _Native = Int32 Function(Uint8, UintPtr, Int64, Int64);
typedef _Plan = int Function(int, int, int, int);
final _plan = _load();

_Plan? _load() {
  const name = 'conest_conversation_reaction_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_Native, _Plan>(name, isLeaf: true);
    if (call(35, 2, 1, 1) != 6 ||
        call(51, 2, 1, 1) != 7 ||
        call(34, 2, 1, 1) != 0 ||
        call(32, 2, 1, 1) != 1) {
      throw StateError('Conversation reaction ABI mismatch.');
    }
    return call;
  }
  return null;
}

enum ReactionAction { ignore, hold, invalid, unavailable, add, remove }

typedef ReactionChange = ({ReactionAction action, DateTime at});

/// Local input toggles the actor's current state. Remote input names the
/// desired state and must advance the actor's persisted clock.
ReactionChange reactionChange({
  required bool local,
  required bool present,
  required bool deleted,
  required bool blocked,
  required bool active,
  required bool bound,
  required String emoji,
  required DateTime? previous,
  required DateTime offered,
}) {
  final prior = previous?.microsecondsSinceEpoch ?? -0x8000000000000000;
  final stamp = offered.microsecondsSinceEpoch;
  final plan = _plan;
  if (plan != null) {
    final flags =
        (local ? 1 : 0) |
        (present ? 2 : 0) |
        (deleted ? 4 : 0) |
        (blocked ? 8 : 0) |
        (active ? 16 : 0) |
        (bound ? 32 : 0);
    final code = plan(flags, emoji.length, prior, stamp);
    if (code < 0 || code > 7) {
      throw StateError('Invalid native reaction decision.');
    }
    return (
      action: ReactionAction.values[code < 6 ? code : code - 2],
      at: code < 6
          ? offered
          : DateTime.fromMicrosecondsSinceEpoch(prior + 1, isUtc: true),
    );
  }
  if (emoji.isEmpty || emoji.length > 32) {
    return (action: ReactionAction.invalid, at: offered);
  }
  if (!bound || deleted || (local && (!present || blocked))) {
    return (
      action: local ? ReactionAction.unavailable : ReactionAction.ignore,
      at: offered,
    );
  }
  if (!present) return (action: ReactionAction.hold, at: offered);
  if (!local && stamp <= prior) {
    return (action: ReactionAction.ignore, at: offered);
  }
  if (local && stamp <= prior && prior == 8640000000000000000) {
    return (action: ReactionAction.unavailable, at: offered);
  }
  return (
    action: local != active ? ReactionAction.add : ReactionAction.remove,
    at: stamp > prior
        ? offered
        : DateTime.fromMicrosecondsSinceEpoch(prior + 1, isUtc: true),
  );
}

/// Hold one latest state per target, sender and emoji. Eviction never
/// marks a control seen, so it remains eligible for subsequent replay.
final class PendingReactions<T extends Object> {
  static const _maxMessages = 128;
  static const _perMessage = 16;
  final _pending = <(String, String), Map<(String, String), (DateTime, T)>>{};

  void clear() => _pending.clear();

  void remember(
    String chat,
    String target,
    String actor,
    String emoji,
    DateTime at,
    T row,
  ) {
    if (target.length > 160 || emoji.isEmpty || emoji.length > 32) return;
    final key = (chat, target);
    final index = (actor, emoji);
    final held = _pending.putIfAbsent(key, () => {});
    final older = held[index];
    if (older != null && !at.isAfter(older.$1)) return;
    held.remove(index);
    held[index] = (at, row);
    if (held.length > _perMessage) held.remove(held.keys.first);
    if (_pending.length > _maxMessages) _pending.remove(_pending.keys.first);
  }

  Iterable<T> take(String chat, String target) =>
      _pending.remove((chat, target))?.values.map((entry) => entry.$2) ?? <T>[];
}

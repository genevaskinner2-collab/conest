part of 'conversation_mutation.dart';

typedef _ObserveNative = Int64 Function(Int64, Int64, Int64, Uint8);
typedef _Observe = int Function(int, int, int, int);

final _observe = _loadObservation();

_Observe? _loadObservation() {
  const name = 'conest_seen_observation_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(name)) return null;
    final call = library.lookupFunction<_ObserveNative, _Observe>(
      name,
      isLeaf: true,
    );
    if (call(50, 50, 0, 0) != 49 ||
        call(50, 50, 0, 2) != 0 ||
        call(50, 50, 0, 1) != 9 ||
        call(50, 50, 128, 3) != 6 ||
        call(0, 0, 0, 3) != -1) {
      throw StateError('Envelope ledger ABI mismatch.');
    }
    return call;
  }
  return null;
}

enum _Observation { duplicate, insert, refresh }

({_Observation action, int expire, bool compact}) _change(
  int length,
  int capacity, {
  required bool known,
  bool digest = false,
  int edits = 0,
}) {
  if (capacity < 0 || capacity > 0xffffffff) {
    throw RangeError.value(capacity, 'capacity');
  }
  final call = _observe;
  if (call != null) {
    final value = call(
      length,
      capacity,
      edits,
      (digest ? 1 : 0) | (known ? 2 : 0),
    );
    if (value < 0) throw StateError('Invalid envelope window.');
    return (
      action: _Observation.values[value & 3],
      expire: value >> 3,
      compact: value & 4 != 0,
    );
  }
  if (known && !digest) {
    return (action: _Observation.duplicate, expire: 0, compact: false);
  }
  final next = known ? length : length + 1;
  final expire = next <= capacity
      ? 0
      : next - capacity + (digest ? 0 : capacity ~/ 10);
  return (
    action: known ? _Observation.refresh : _Observation.insert,
    expire: expire,
    compact: digest && (edits >= 128 || expire > 1),
  );
}

/// Only this owner mutates the O(1) membership mirror. The vault sees
/// immutable FIFO snapshots with no reference back to the owner or to an
/// in-flight later version. Digest keys retain JSON insertion order.
final class SeenLedger {
  final _seen = <String>{};
  WeakReference<List<String>>? _source;
  static bool get native => _observe != null;

  // Sparse encoding retries only controller-owned immutable collections.
  // Never authorize an arbitrary ListBase, map wrapper or cast view.
  static bool owns(Object? value) =>
      value is _EnvelopeIds || value is _DigestPage;

  bool contains(String id) => _seen.contains(id);

  void restore(List<String> stored) {
    _seen
      ..clear()
      ..addAll(stored);
    _source = WeakReference(stored);
  }

  List<String> observe(List<String> stored, String id, int capacity) {
    if (!identical(stored, _source?.target)) restore(stored);
    final plan = _change(stored.length, capacity, known: contains(id));
    if (plan.action == _Observation.duplicate) return stored;
    final _EnvelopeIds next;
    if (plan.expire != 0) {
      // Rebuild on overflow only. If a legacy vault contains duplicate
      // IDs across the cut, the retained copy still blocks replay.
      final kept = stored.length + 1 - plan.expire;
      next = _EnvelopeIds(
        List<String>.generate(
          kept,
          (index) => index + plan.expire == stored.length
              ? id
              : stored[index + plan.expire],
          growable: false,
        ),
      );
      restore(next);
    } else {
      final rows = stored is _EnvelopeIds
          ? stored._values
          : List<String>.of(stored, growable: false);
      next = _EnvelopeIds(_Pages<String>.append(rows, id));
      _seen.add(id);
      _source = WeakReference(next);
    }
    return next;
  }

  static Map<String, String> recordDigest(
    Map<String, String> stored,
    String id,
    String value,
    int capacity,
  ) {
    final page = stored is _DigestPage ? stored : null;
    final plan = _change(
      stored.length,
      capacity,
      digest: true,
      known: stored.containsKey(id),
      edits: page == null ? 0 : page._tail.length + page._omitted.length,
    );
    if (page == null || plan.compact) {
      // Detach caller-provided containers and normalize oversize legacy
      // maps in one pass, without repeated removal at the front.
      final base = <String, String>{};
      var skip = plan.expire;
      // Never pass a closure holding the private map to an external
      // container. A custom forEach could save and invoke it later.
      for (final key in stored.keys) {
        if (key == id) continue;
        if (skip > 0) {
          skip--;
        } else {
          base[key] = stored[key]!;
        }
      }
      if (skip == 0) base[id] = value;
      return _DigestPage(base, const {}, const {});
    }
    final tail = Map<String, String>.of(page._tail);
    final omitted = Set<String>.of(page._omitted);
    if (plan.action == _Observation.refresh) {
      tail.remove(id);
      if (page._base.containsKey(id)) omitted.add(id);
    }
    tail[id] = value;
    if (plan.expire != 0) {
      // Omitted keys are bounded by the core's compaction decision.
      if (omitted.length == page._base.length) {
        tail.remove(tail.keys.first);
      } else {
        omitted.add(
          page._base.keys.firstWhere((key) => !omitted.contains(key)),
        );
      }
    }
    return _DigestPage(page._base, tail, omitted);
  }
}

final class _EnvelopeIds extends ListBase<String> {
  _EnvelopeIds(this._values);
  final List<String> _values;
  @override
  int get length => _values.length;
  @override
  String operator [](int index) => _values[index];
  @override
  set length(int value) => throw UnsupportedError('Immutable envelope ledger.');
  @override
  void operator []=(int index, String value) =>
      throw UnsupportedError('Immutable envelope ledger.');
}

final class _DigestPage extends MapBase<String, String> {
  _DigestPage(this._base, this._tail, this._omitted);
  final Map<String, String> _base;
  final Map<String, String> _tail;
  final Set<String> _omitted;

  @override
  int get length => _base.length - _omitted.length + _tail.length;
  @override
  String? operator [](Object? key) =>
      _tail[key] ?? (_omitted.contains(key) ? null : _base[key]);
  @override
  bool containsKey(Object? key) => this[key] != null;
  @override
  Iterable<String> get keys sync* {
    for (final key in _base.keys) {
      if (!_omitted.contains(key)) yield key;
    }
    yield* _tail.keys;
  }

  @override
  void forEach(void Function(String key, String value) action) {
    _base.forEach((key, value) {
      if (!_omitted.contains(key)) action(key, value);
    });
    _tail.forEach(action);
  }

  @override
  void clear() => throw UnsupportedError('Immutable digest ledger.');
  @override
  String? remove(Object? key) =>
      throw UnsupportedError('Immutable digest ledger.');
  @override
  void operator []=(String key, String value) =>
      throw UnsupportedError('Immutable digest ledger.');
}

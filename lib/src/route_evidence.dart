import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'models.dart';
import 'native_library.dart';

typedef _Action =
    int Function(Pointer<Void>, int, int, int, Pointer<Uint16>, int);
typedef _ActionNative =
    Int32 Function(
      Pointer<Void>,
      Uint8,
      Int64,
      Uint32,
      Pointer<Uint16>,
      UintPtr,
    );

final class _Api implements Finalizable {
  _Api(this.create, this.drop, this.call, this.probes) {
    _release.attach(this, data.cast());
  }

  final Pointer<Void> Function() create;
  final NativeFinalizer drop;
  final _Action call;
  final bool probes;
  // Synchronous scratch shared by the isolate. A single query returns at
  // most 64 public route keys. A caller never observes native-backed data.
  static const capacity = 64 * 1025;
  static final _release = NativeFinalizer(malloc.nativeFree);
  final data = calloc<Uint16>(capacity);
  late final Uint16List words = data.asTypedList(capacity);

  static _Api? load() {
    const open = 'conest_route_evidence_new_v1';
    const free = 'conest_route_evidence_free_v1';
    const action = 'conest_route_evidence_v1';
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!lib.providesSymbol(action) ||
          !lib.providesSymbol(open) ||
          !lib.providesSymbol(free)) {
        return null;
      }
      const next = 'conest_route_evidence_v2';
      final probes = lib.providesSymbol(next);
      return _Api(
        lib.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          open,
        ),
        NativeFinalizer(lib.lookup(free)),
        lib.lookupFunction<_ActionNative, _Action>(
          probes ? next : action,
          isLeaf: true,
        ),
        probes,
      );
    }
    return null;
  }
}

/// One authority for in-flight route memory per controller. A missing ABI
/// selects the compatibility implementation for the whole lifetime.
abstract interface class RouteEvidence {
  static final _api = _Api.load();
  static bool get native => _api != null;
  static bool get probesNative => _api?.probes ?? false;
  factory RouteEvidence() {
    final api = _api;
    return api == null ? _Local() : _Rust(api);
  }

  void reset();
  bool startProbe(String peer, String id);
  bool matchesProbe(String peer, String id);
  bool finishProbe(String peer, String id);
  bool allowReply(String peer, int now, {required bool commit});
  CapabilityRequest capabilities(String peer, int now);
  int get confirmedCount;
  bool confirmed(String key);
  bool handedOff(String key);
  void stored(String key, String route, int now);
  void sent(
    String peer,
    String key,
    String route,
    MessageRoute? family,
    int now,
  );
  void confirm(String peer, String key, Set<MessageRoute>? arrived);
  void probe(String peer, String route, int now, {required bool answered});
  Set<String> stores(String key, {int? freshAt});
  Set<String> suspects(String peer, int now);
}

final class _Rust implements RouteEvidence, Finalizable {
  _Rust(this.api) : handle = api.create() {
    if (handle == nullptr) throw StateError('Cannot create route evidence');
    api.drop.attach(this, handle);
  }

  final _Api api;
  late final _Local? _legacy = api.probes ? null : _Local();
  final Pointer<Void> handle;

  int _run(
    int operation, {
    String peer = '',
    String key = '',
    String route = '',
    int now = 0,
    int families = 0,
  }) {
    // Limit only the advisory delivery cache, never a message or receipt.
    if (peer.length > 1024 ||
        key.length > 4096 ||
        route.length > 1024 ||
        (peer.isEmpty &&
            (operation >= 11 || (operation >= 5 && operation <= 8))) ||
        (key.isEmpty &&
            (operation >= 2 && operation <= 6 ||
                operation == 9 ||
                operation == 10 ||
                operation >= 12 && operation <= 14)) ||
        (route.isEmpty &&
            (operation == 4 ||
                operation == 5 ||
                operation == 7 ||
                operation == 8))) {
      return 0;
    }
    final words = api.words;
    words[0] = peer.length;
    words[1] = key.length;
    words[2] = route.length;
    final start = 3 + peer.length;
    final end = start + key.length;
    if (peer.isNotEmpty) words.setRange(3, start, peer.codeUnits);
    if (key.isNotEmpty) words.setRange(start, end, key.codeUnits);
    if (route.isNotEmpty) {
      words.setRange(end, end + route.length, route.codeUnits);
    }
    final n = api.call(
      handle,
      operation,
      now,
      families,
      api.data,
      words.length,
    );
    if (n < 0 || n > words.length) {
      throw StateError('Invalid route evidence response');
    }
    return n;
  }

  Set<String> _routes(int end) {
    if (end == 0) return const {};
    final result = <String>{};
    final words = api.words;
    for (var i = 0; i < end;) {
      final size = words[i++];
      if (size == 0 || size > 1024 || i + size > end) {
        throw StateError('Invalid route evidence key');
      }
      result.add(String.fromCharCodes(words, i, i + size));
      i += size;
    }
    return result;
  }

  @override
  void reset() {
    _run(0);
    _legacy?.reset();
  }

  @override
  bool startProbe(String peer, String id) =>
      _legacy?.startProbe(peer, id) ?? (_run(12, peer: peer, key: id) == 1);
  @override
  bool matchesProbe(String peer, String id) =>
      _legacy?.matchesProbe(peer, id) ?? (_run(13, peer: peer, key: id) == 1);
  @override
  bool finishProbe(String peer, String id) =>
      _legacy?.finishProbe(peer, id) ?? (_run(14, peer: peer, key: id) == 1);
  @override
  bool allowReply(String peer, int now, {required bool commit}) =>
      _legacy?.allowReply(peer, now, commit: commit) ??
      (_run(commit ? 16 : 15, peer: peer, now: now) == 1);
  @override
  CapabilityRequest capabilities(String peer, int now) =>
      _legacy?.capabilities(peer, now) ??
      CapabilityRequest.values[_run(17, peer: peer, now: now)];
  @override
  int get confirmedCount => _run(1);
  @override
  bool confirmed(String key) => _run(2, key: key) == 1;
  @override
  bool handedOff(String key) => _run(3, key: key) == 1;
  @override
  void stored(String key, String route, int now) =>
      _run(4, key: key, route: route, now: now);
  @override
  void sent(
    String peer,
    String key,
    String route,
    MessageRoute? family,
    int now,
  ) => _run(
    5,
    peer: peer,
    key: key,
    route: route,
    now: now,
    families: family == null ? 0 : 1 << family.family.index,
  );
  @override
  void confirm(String peer, String key, Set<MessageRoute>? arrived) {
    final mask = arrived?.fold<int>(0, (m, r) => m | (1 << r.family.index));
    _run(6, peer: peer, key: key, families: mask ?? 0xffffffff);
  }

  @override
  void probe(String peer, String route, int now, {required bool answered}) =>
      _run(answered ? 7 : 8, peer: peer, route: route, now: now);
  @override
  Set<String> stores(String key, {int? freshAt}) =>
      _routes(_run(freshAt == null ? 9 : 10, key: key, now: freshAt ?? 0));
  @override
  Set<String> suspects(String peer, int now) =>
      _routes(_run(11, peer: peer, now: now));
}

enum CapabilityRequest { wait, pending, send }

final class _Local implements RouteEvidence {
  final _probes = <String, String>{};
  final _lastAsk = <String, int>{};
  final _replies = <String, List<int>>{};
  bool _validPeer(String id) => id.isNotEmpty && id.length <= 1024;

  @override
  bool startProbe(String peer, String id) {
    if (!_validPeer(peer) ||
        id.isEmpty ||
        id.length > 4096 ||
        _probes.length >= 64 ||
        _probes.containsKey(id)) {
      return false;
    }
    _probes[id] = peer;
    return true;
  }

  @override
  bool matchesProbe(String peer, String id) => _probes[id] == peer;
  @override
  bool finishProbe(String peer, String id) =>
      matchesProbe(peer, id) && _probes.remove(id) != null;
  @override
  bool allowReply(String peer, int now, {required bool commit}) {
    if (!_validPeer(peer)) return false;
    final times = _replies[peer];
    bool recent(int then) => then <= now && now - then < 60000000;
    if (times != null && times.length >= 30 && times.every(recent)) {
      return false;
    }
    if (commit) {
      final rows = _recent(_replies, peer, 4096, () => <int>[]);
      rows.removeWhere((then) => !recent(then));
      rows.add(now);
    }
    return true;
  }

  @override
  CapabilityRequest capabilities(String peer, int now) {
    if (!_validPeer(peer)) return CapabilityRequest.wait;
    final last = _lastAsk[peer];
    if (last != null && last <= now && now - last < 60000000) {
      return now - last < 20000000
          ? CapabilityRequest.pending
          : CapabilityRequest.wait;
    }
    _lastAsk.remove(peer);
    if (_lastAsk.length >= 4096) _lastAsk.remove(_lastAsk.keys.first);
    _lastAsk[peer] = now;
    return CapabilityRequest.send;
  }

  final _sent = <String, Map<String, MessageRoute?>>{};
  final _confirmed = <String, Set<MessageRoute>>{};
  final _stores = <String, Map<String, int>>{};
  final _missing = <String, Map<String, int>>{};
  static const _wait = 8000000;
  static const _forget = 600000000;
  static const _refresh = 1800000000;

  @override
  void reset() {
    _sent.clear();
    _confirmed.clear();
    _stores.clear();
    _missing.clear();
    _probes.clear();
    _lastAsk.clear();
    _replies.clear();
  }

  @override
  int get confirmedCount => _confirmed.length;
  @override
  bool confirmed(String key) => _confirmed.containsKey(key);
  @override
  bool handedOff(String key) => _sent.containsKey(key);

  T _recent<T>(Map<String, T> rows, String key, int cap, T Function() create) {
    final value = rows.remove(key) ?? create();
    if (rows.length >= cap) rows.remove(rows.keys.first);
    return rows[key] = value;
  }

  @override
  void stored(String key, String route, int now) {
    if (confirmed(key)) return;
    final rows = _recent(_stores, key, 2048, () => <String, int>{});
    if (rows.length < 16 || rows.containsKey(route)) rows[route] = now;
  }

  void _prune(Map<String, int> rows, int now) =>
      rows.removeWhere((_, since) => now < since || now - since > _forget);

  @override
  void sent(
    String peer,
    String key,
    String route,
    MessageRoute? family,
    int now,
  ) {
    final known = _confirmed[key];
    if (known != null && (family == null || known.contains(family.family))) {
      return;
    }
    final sent = _recent(_sent, key, 4096, () => <String, MessageRoute?>{});
    if (sent.length < 16 || sent.containsKey(route)) {
      sent[route] = family?.family;
    }
    final pending = _recent(_missing, peer, 4096, () => <String, int>{});
    _prune(pending, now);
    if (pending.length < 64) pending.putIfAbsent(route, () => now);
  }

  @override
  void confirm(String peer, String key, Set<MessageRoute>? arrived) {
    _stores.remove(key);
    final families = _recent(_confirmed, key, 2048, () => <MessageRoute>{});
    final named = (arrived ?? MessageRoute.values).map((r) => r.family).toSet();
    families.addAll(named);
    final sent = _sent[key];
    if (sent == null) return;
    final pending = _missing[peer];
    sent.removeWhere((route, family) {
      if (family != null && !named.contains(family)) return false;
      pending?.remove(route);
      return true;
    });
    if (sent.isEmpty) _sent.remove(key);
    if (pending != null && pending.isEmpty) _missing.remove(peer);
  }

  @override
  void probe(String peer, String route, int now, {required bool answered}) {
    if (answered) {
      final rows = _missing[peer];
      rows?.remove(route);
      if (rows != null && rows.isEmpty) _missing.remove(peer);
      return;
    }
    final rows = _recent(_missing, peer, 4096, () => <String, int>{});
    if (rows.length < 64 || rows.containsKey(route)) rows[route] = now - _wait;
  }

  @override
  Set<String> stores(String key, {int? freshAt}) {
    final rows = _stores[key];
    if (rows == null) return const {};
    return {
      for (final e in rows.entries)
        if (freshAt == null ||
            (freshAt >= e.value && freshAt - e.value < _refresh))
          e.key,
    };
  }

  @override
  Set<String> suspects(String peer, int now) {
    final rows = _missing[peer];
    if (rows == null) return const {};
    _prune(rows, now);
    if (rows.isEmpty) _missing.remove(peer);
    return {
      for (final e in rows.entries)
        if (now - e.value >= _wait) e.key,
    };
  }
}

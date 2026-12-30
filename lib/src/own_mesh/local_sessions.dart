import 'dart:async';

import 'mesh_owner.dart';

/// Bounded, isolate-local claims. Each resource family owns a separate
/// pool. The original radio ABI decides acquisition and release for both
/// hardware resources and bot API clients, using only counts and flags.
final class LocalSessions<K extends Object> {
  final _slots = <K, _Slot<K>>{};

  LocalSession<K> request(K key) {
    final claim = LocalSession<K>._(this, key);
    final slot = _slots[key];
    final action = MeshOwner.radioSession(
      resources: _slots.length,
      waiting: slot?.waiting.length ?? 0,
      held: slot?.holder != null,
      uncertain: slot != null && slot.holder == null,
    );
    switch (action) {
      case RadioAction.open:
        _slots[key] = _Slot<K>(claim);
        claim._ready.complete(true);
      case RadioAction.wait:
        slot!.waiting.add(claim);
      default:
        claim._ready.complete(false);
    }
    return claim;
  }

  void _cancel(LocalSession<K> claim) {
    final slot = _slots[claim._key];
    if (slot != null && slot.waiting.remove(claim)) {
      claim._ready.complete(false);
    }
  }

  void _finish(LocalSession<K> claim, bool confirmed) {
    final key = claim._key;
    final slot = _slots[key];
    if (slot == null) return;
    final action = MeshOwner.radioSession(
      resources: _slots.length,
      waiting: slot.waiting.length,
      held: slot.holder != null,
      uncertain: slot.holder == null,
      finished: true,
      current: identical(slot.holder, claim),
      confirmed: confirmed,
    );
    switch (action) {
      case RadioAction.release:
        _slots.remove(key);
      case RadioAction.handoff:
        final next = slot.waiting.removeAt(0);
        slot.holder = next;
        next._ready.complete(true);
      case RadioAction.quarantine:
        // Retain just the bounded resource key. A timeout, a new profile
        // or a new caller cannot prove that the platform released it.
        slot.holder = null;
        for (final waiter in slot.waiting) {
          waiter._ready.complete(false);
        }
        slot.waiting.clear();
      default:
        return;
    }
  }
}

final class _Slot<K extends Object> {
  _Slot(this.holder);
  LocalSession<K>? holder;
  final waiting = <LocalSession<K>>[];
}

/// An opening or connected owner retains this claim until the exact API
/// or platform handle closes. A stale completion cannot retire its successor.
final class LocalSession<K extends Object> {
  LocalSession._(this._pool, this._key);
  final LocalSessions<K> _pool;
  final K _key;
  final _ready = Completer<bool>();

  bool get current => identical(_pool._slots[_key]?.holder, this);
  Future<bool> get ready => _ready.future;
  void cancel() => _pool._cancel(this);
  void finish({required bool confirmed}) => _pool._finish(this, confirmed);
}

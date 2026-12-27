import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, VoidCallback;

/// Opaque identifiers from the authenticated provider, never download URLs.
typedef ProfileAvatarKey = ({String profileId, String revision});

/// Bound to one provider login. The source checks access and image dimensions
/// and stops reading at the supplied byte limit before returning a thumbnail.
abstract interface class ProfileAvatarSource {
  Future<Uint8List?> thumbnail(ProfileAvatarKey key, int maxBytes);
}

typedef _PendingPreview = ({
  Completer<Uint8List?> request,
  Future<Uint8List?> delivery,
});

// Expose only observation. Returning the notifier itself would let a host
// reset the session after revocation or dispose it before listeners run.
final class _SessionStatus implements ValueListenable<bool> {
  _SessionStatus(this._closed);

  final ValueListenable<bool> _closed;

  @override
  bool get value => _closed.value;

  @override
  void addListener(VoidCallback listener) => _closed.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      _closed.removeListener(listener);
}

/// Create one cache per import session. Close on cancellation, sign-out or
/// revocation. Nothing is persisted or applied to the user's profile.
final class ProfileAvatarCache {
  ProfileAvatarCache(this._source);

  static const maxEntries = 16;
  static const maxBytes = 1024 * 1024;
  static const maxThumbnailBytes = 256 * 1024;
  static const maxConcurrent = 3;

  final ProfileAvatarSource _source;
  final _entries = <ProfileAvatarKey, Uint8List>{};
  final _pending = <ProfileAvatarKey, _PendingPreview>{};
  int _bytes = 0;
  final _closed = ValueNotifier(false);

  /// Hide even an already decoded preview when this session ends. Hosts
  /// must listen while displaying it and release their own image references.
  late final ValueListenable<bool> closed = _SessionStatus(_closed);

  // A cache hit or completed read may still be awaiting delivery when
  // the user signs out. Check the session as the future resolves.
  Uint8List? _ifOpen(Uint8List? bytes) => _closed.value ? null : bytes;

  // UTF-8 replaces isolated surrogates with U+FFFD. Never let distinct
  // cache keys address the same provider resource through that conversion.
  static bool _validPart(String value) =>
      value.isNotEmpty &&
      value.length <= 512 &&
      !value.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff);

  /// Use a new revision whenever a provider changes the picture. Never
  /// queue excess work or substitute another revision on a cache miss.
  Future<Uint8List?> preview(ProfileAvatarKey key) {
    if (_closed.value ||
        !_validPart(key.profileId) ||
        !_validPart(key.revision)) {
      return Future.value(null);
    }
    final hit = _entries.remove(key);
    if (hit != null) {
      _entries[key] = hit;
      return Future.microtask(() => _ifOpen(hit));
    }
    final pending = _pending[key];
    if (pending != null) return pending.delivery;
    if (_pending.length >= maxConcurrent) return Future.value(null);

    final request = Completer<Uint8List?>();
    final delivery = request.future.then(_ifOpen);
    _pending[key] = (request: request, delivery: delivery);
    unawaited(_load(key, request));
    return delivery;
  }

  Future<void> _load(
    ProfileAvatarKey key,
    Completer<Uint8List?> request,
  ) async {
    Uint8List? result;
    try {
      final Uint8List? bytes;
      try {
        bytes = await _source.thumbnail(key, maxThumbnailBytes);
      } on StateError {
        // The provider can close before or during a shared read.
        return;
      }
      if (_closed.value ||
          bytes == null ||
          bytes.isEmpty ||
          bytes.length > maxThumbnailBytes) {
        return;
      }
      // A small view can retain a large backing buffer. Own only the slice.
      final copy = Uint8List.fromList(bytes).asUnmodifiableView();
      while (_entries.length >= maxEntries || _bytes + copy.length > maxBytes) {
        _bytes -= _entries.remove(_entries.keys.first)!.length;
      }
      _entries[key] = copy;
      _bytes += copy.length;
      result = copy;
    } on Exception {
      // A failed preview can be retried without retaining provider errors.
    } finally {
      _pending.remove(key);
      if (!request.isCompleted) request.complete(result);
    }
  }

  void close() {
    if (_closed.value) return;
    _entries.clear();
    _bytes = 0;
    for (final pending in _pending.values) {
      pending.request.complete(null);
    }
    _pending.clear();
    _closed.value = true;
  }
}

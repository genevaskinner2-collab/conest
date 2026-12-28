import 'dart:typed_data';

import 'group_file_store.dart';

/// Serves a single signed file identity. The service owning this provider binds
/// [authorize] to its group/event ID and the authenticated requesting peer.
class GroupFileProvider {
  GroupFileProvider({
    required this.store,
    required this.authorize,
    this.authorizeRecipient,
    required this.persistSharing,
    required bool sharing,
  }) : _sharing = sharing;

  final GroupFileStore store;
  final Future<bool> Function(String peer) authorize;
  final Future<bool Function()?> Function(String peer)? authorizeRecipient;
  final Future<void> Function(bool sharing) persistSharing;
  bool _sharing;
  int _generation = 0;
  int _reading = 0;
  Future<Set<int>>? _checking;
  Future<void> _settings = Future.value();

  bool get sharing => _sharing;

  /// Carry this through queuing, disk reads and encryption. Re-enabling
  /// sharing later must never revive an already withdrawn reply.
  bool Function() sharingPermit() {
    final generation = _generation;
    return () => _sharing && generation == _generation;
  }

  Future<bool Function()?> _permit(String peer) async {
    final shared = sharingPermit();
    if (!shared() || !await authorize(peer) || !shared()) return null;
    final capture = authorizeRecipient;
    if (capture == null) return shared;
    final current = await capture(peer);
    if (current == null) return null;
    return () => shared() && current() && shared();
  }

  /// Disables immediately, including requests already awaiting disk reads.
  /// Enabling waits for persistence so a failed save cannot silently enable it.
  Future<void> setSharing(bool value) {
    final generation = ++_generation;
    if (!value) _sharing = false;
    final result = _settings.then((_) async {
      await persistSharing(value);
      if (generation == _generation) _sharing = value;
    });
    _settings = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<Set<int>> availability(String peer) async {
    final permit = await _permit(peer);
    if (permit == null || !permit()) return {};
    final checking = _checking ??= store.recover();
    Set<int> pieces;
    try {
      pieces = await checking;
    } finally {
      if (identical(_checking, checking)) _checking = null;
    }
    if ((authorizeRecipient == null && (!permit() || !await authorize(peer))) ||
        !permit()) {
      return {};
    }
    return Set.unmodifiable(pieces);
  }

  Future<Uint8List?> readPiece(String peer, int index) async {
    store.manifest.lengthOf(index);
    if (_reading >= 4) throw StateError('Group file provider is busy.');
    _reading++;
    try {
      final permit = await _permit(peer);
      if (permit == null || !permit()) return null;
      final bytes = await store.readPiece(index);
      if ((authorizeRecipient == null &&
              (!permit() || !await authorize(peer))) ||
          !permit()) {
        return null;
      }
      return bytes;
    } finally {
      _reading--;
    }
  }
}

import 'dart:typed_data';

import 'owned_piece.dart';
import 'provider.dart';

/// Pinned owned HTTPS collection. No redirects, retries or URL overrides.
abstract interface class OwnedDavCollection implements PieceGrant {
  /// One direct child. After any wait, consume [authorize] immediately
  /// before issuing the PUT, without yielding. Abort on denial or cancel.
  Future<int> put(
    String binding,
    Uint8List sealed, {
    required String ifNoneMatch,
    required Future<void> cancelled,
    required bool Function() authorize,
  });
}

/// Dormant conditional create. A 412 does not prove content or ownership.
final class DavPieceCreate {
  DavPieceCreate(this._collection) : _attempt = PieceAttempt(_collection);
  final OwnedDavCollection _collection;
  final PieceAttempt _attempt;

  void cancel() => _attempt.cancel();

  Future<PieceCreation> create(
    ProviderDescriptor descriptor,
    Uint8List sealed,
  ) => _attempt.publish(descriptor, sealed, (bytes, authorize) async {
    final status = await _collection.put(
      descriptor.binding,
      bytes,
      ifNoneMatch: '*',
      cancelled: _attempt.cancelled,
      authorize: authorize,
    );
    return switch (status) {
      201 => true,
      412 => false,
      _ => null,
    };
  });
}

import 'dart:typed_data';

import 'owned_piece.dart';
import 'provider.dart';

/// Requires a native pinned handle to the owned directory. No path fallback.
abstract interface class OwnedPieceWriter implements PieceGrant {
  /// Stage privately. Refuse links and replacement. Consume [authorize] once
  /// immediately before atomic publication without yielding. Abort on denial
  /// or cancellation. Clean up only this attempt's staging file. Return true
  /// after durable creation, false on collision and throw otherwise.
  Future<bool> createExclusive(
    String binding,
    Uint8List sealed,
    Future<void> cancelled, {
    required bool Function() authorize,
  });
}

/// Dormant exclusive write. No paths or grants are persisted.
final class LocalPieceCreate {
  LocalPieceCreate(this._writer) : _attempt = PieceAttempt(_writer);
  final OwnedPieceWriter _writer;
  final PieceAttempt _attempt;

  void cancel() => _attempt.cancel();

  Future<PieceCreation> create(
    ProviderDescriptor descriptor,
    Uint8List sealed,
  ) => _attempt.publish(
    descriptor,
    sealed,
    (bytes, authorize) => _writer.createExclusive(
      descriptor.binding,
      bytes,
      _attempt.cancelled,
      authorize: authorize,
    ),
  );
}

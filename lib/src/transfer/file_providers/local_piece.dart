import 'dart:typed_data';

import 'owned_piece.dart';
import 'provider.dart';

/// Requires a native pinned handle to the owned directory. No path fallback.
abstract interface class OwnedPieceDirectory implements PieceGrant {
  /// Open regular children only. Refuse links, reject trailing data, verify
  /// the pinned grant at open and stop I/O on cancellation.
  Future<Uint8List?> readExact(
    String binding,
    int length,
    Future<void> cancelled,
  );
}

/// Dormant read. Restart requires fresh authorization.
final class LocalPieceRead {
  LocalPieceRead(this._directory) : _attempt = PieceAttempt(_directory);
  final OwnedPieceDirectory _directory;
  final PieceAttempt _attempt;

  void cancel() => _attempt.cancel();

  Future<Uint8List?> fetch(ProviderDescriptor descriptor) async {
    if (!_attempt.start(descriptor)) return null;
    try {
      if (!_attempt.current(descriptor)) return null;
      final data = await _attempt.wait(
        _directory.readExact(
          descriptor.binding,
          descriptor.length,
          _attempt.cancelled,
        ),
      );
      if (data == null || data.length != descriptor.length) return null;
      final bytes = Uint8List.fromList(data);
      return await PieceAttempt.digest(bytes) == descriptor.digest &&
              _attempt.current(descriptor)
          ? bytes
          : null;
    } on Exception {
      return null;
    } finally {
      cancel();
    }
  }
}

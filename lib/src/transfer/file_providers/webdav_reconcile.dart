import 'dart:typed_data';

import 'owned_piece.dart';
import 'provider.dart';

/// Fresh grant pinned to one account and owned HTTPS collection.
abstract interface class DavReadGrant implements PieceGrant {
  /// One direct child, refusing redirects, retries and compression. Verify
  /// the pinned grant before GET. Supply bounded chunks in order until
  /// [accept] refuses or cancellation. Return status only at exact EOF.
  Future<int> getPiece(
    String binding,
    bool Function(Uint8List) accept,
    Future<void> cancelled,
  );
}

/// Read-only check after a lost PUT response or conflict. A match proves
/// neither ownership nor delivery. Failure never proves absence.
final class DavReconciliation {
  DavReconciliation(this._grant) : _attempt = PieceAttempt(_grant);
  final DavReadGrant _grant;
  final PieceAttempt _attempt;

  void cancel() => _attempt.cancel();

  Future<bool> matches(ProviderDescriptor descriptor) async {
    if (!_attempt.start(descriptor)) return false;
    var reading = true;
    try {
      if (!_attempt.current(descriptor)) return false;
      final bytes = Uint8List(descriptor.length);
      var offset = 0;
      bool accept(Uint8List chunk) {
        if (!reading) return false;
        if (chunk.isEmpty ||
            chunk.length > bytes.length - offset ||
            !_attempt.current(descriptor)) {
          cancel();
          return false;
        }
        bytes.setRange(offset, offset + chunk.length, chunk);
        offset += chunk.length;
        return true;
      }

      final status = await _attempt.wait(
        _grant.getPiece(descriptor.binding, accept, _attempt.cancelled),
      );
      reading = false;
      if (status != 200 || offset != bytes.length) return false;
      return await PieceAttempt.digest(bytes) == descriptor.digest &&
          _attempt.current(descriptor);
    } on Exception {
      return false;
    } finally {
      reading = false;
      cancel();
    }
  }
}

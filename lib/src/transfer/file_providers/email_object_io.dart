import 'dart:async';
import 'dart:typed_data';

import '../../email/carrier_mail.dart' show maxCarrierMailBytes;

/// Both ports are pinned to one account and one authenticated descriptor.
/// Implementations must abort on cancellation and refuse session changes.
abstract interface class ObjectSmtp {
  /// Build the complete encrypted message for the pinned recipient locally.
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled);

  /// Use the owner's paced sender. Acceptance conveys no cleanup authority.
  Future<void> submit(Uint8List message, Future<void> cancelled);
}

abstract interface class ObjectImap {
  /// Limit bytes during fetch, without marking or deleting the message.
  Future<Uint8List?> peek(int maxBytes, Future<void> cancelled);

  /// Authenticate the object binding and bound output during decoding.
  Future<Uint8List?> decode(
    Uint8List message,
    int maxBytes,
    Future<void> cancelled,
  );
}

enum MailSubmission { skipped, accepted, uncertain }

/// Disabled, single-use I/O for one sealed piece. The scheduler must supply
/// live authorization and verify the returned bytes against the signed digest.
/// Reconcile interrupted sends with the outbox before starting a new attempt.
final class EmailObjectIo {
  EmailObjectIo(this._length, this._allowed);

  final int _length;
  final bool Function() _allowed;
  final _stop = Completer<void>();
  bool _started = false;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  bool get _active => !_stop.isCompleted && _allowed();

  bool _begin() {
    if (_started || _length <= 0 || _length > maxCarrierMailBytes) return false;
    _started = true;
    return _active;
  }

  /// A submitted message may already be in transit when cancelled.
  Future<MailSubmission> send(ObjectSmtp smtp, Uint8List sealed) async {
    if (!_begin() || sealed.length != _length) {
      return MailSubmission.skipped;
    }
    final message = await smtp.encode(Uint8List.fromList(sealed), _stop.future);
    if (!_active || message.isEmpty || message.length > maxCarrierMailBytes) {
      return MailSubmission.skipped;
    }
    await smtp.submit(Uint8List.fromList(message), _stop.future);
    return _active ? MailSubmission.accepted : MailSubmission.uncertain;
  }

  Future<Uint8List?> fetch(ObjectImap imap) async {
    if (!_begin()) return null;
    final message = await imap.peek(maxCarrierMailBytes, _stop.future);
    if (!_active ||
        message == null ||
        message.isEmpty ||
        message.length > maxCarrierMailBytes) {
      return null;
    }
    final bytes = await imap.decode(
      Uint8List.fromList(message),
      _length,
      _stop.future,
    );
    if (!_active || bytes == null || bytes.length != _length) return null;
    return Uint8List.fromList(bytes);
  }
}

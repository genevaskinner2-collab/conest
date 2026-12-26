import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../email/carrier_mail.dart' show maxCarrierMailBytes;

/// Both ports are pinned to one account and one authenticated descriptor.
/// Implementations must abort on cancellation and refuse session changes.
abstract interface class ObjectSmtp {
  /// Build the complete encrypted message for the pinned recipient locally.
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled);

  /// Use the owner's paced sender. Acceptance conveys no cleanup authority.
  /// After pacing, call [authorize] immediately before dispatch without
  /// yielding. Return without sending on denial. Otherwise complete normally
  /// only on acceptance. Never retry internally.
  Future<void> submit(
    Uint8List message,
    Future<void> cancelled, {
    required bool Function() authorize,
  });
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
/// live authorization and the sealed length and SHA-256 from the same
/// authenticated descriptor. A digest alone does not establish ownership.
/// Reconcile interrupted sends with the outbox before starting a new attempt.
final class EmailObjectIo {
  EmailObjectIo(this._length, this._digest, this._allowed) : _readOnly = false;

  /// Use for an uncertain outbox entry after restart. The owner must restore
  /// the account and authenticate the full descriptor before opening IMAP.
  /// A matching copy is not recipient completion. A missing copy cannot
  /// authorize a retry. Neither result clears the owner's reservation.
  EmailObjectIo.recoverUncertain(this._length, this._digest, this._allowed)
    : _readOnly = true;

  final bool _readOnly;

  final int _length;
  final String _digest;
  final bool Function() _allowed;
  final _stop = Completer<void>();
  bool _started = false;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  bool get _active => !_stop.isCompleted && _allowed() && !_stop.isCompleted;

  bool _begin() {
    if (_started || _length <= 0 || _length > maxCarrierMailBytes) return false;
    _started = true;
    return _digest.length == 64 &&
        RegExp(r'^[0-9a-f]{64}$').hasMatch(_digest) &&
        _active;
  }

  static String _hash(Uint8List bytes) => sha256.convert(bytes).toString();

  static Future<String> _backgroundHash(Uint8List bytes) =>
      Isolate.run(() => _hash(bytes));

  Future<Uint8List?> _verify(Uint8List bytes) async {
    if (bytes.length != _length) return null;
    final snapshot = Uint8List.fromList(bytes);
    final actual = _length <= 64 * 1024
        ? _hash(snapshot)
        : await _backgroundHash(snapshot);
    return actual == _digest ? snapshot : null;
  }

  /// A submitted message may already be in transit when cancelled.
  Future<MailSubmission> send(ObjectSmtp smtp, Uint8List sealed) async {
    if (_readOnly || !_begin()) return MailSubmission.skipped;
    final bytes = await _verify(sealed);
    if (bytes == null || !_active) return MailSubmission.skipped;
    final message = await smtp.encode(bytes.asUnmodifiableView(), _stop.future);
    if (!_active || message.isEmpty || message.length > maxCarrierMailBytes) {
      return MailSubmission.skipped;
    }
    var pending = true;
    var dispatched = false;
    try {
      await smtp.submit(
        Uint8List.fromList(message),
        _stop.future,
        authorize: () {
          if (!pending) return false;
          pending = false;
          dispatched = _active;
          return dispatched;
        },
      );
      if (!dispatched) return MailSubmission.skipped;
      return _active ? MailSubmission.accepted : MailSubmission.uncertain;
    } on Exception {
      // A lost acknowledgement or failed final permission check cannot
      // rule out delivery once dispatch was authorized.
      if (dispatched) return MailSubmission.uncertain;
      rethrow;
    } finally {
      pending = false;
    }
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
    if (!_active || bytes == null) return null;
    final snapshot = await _verify(bytes);
    return _active ? snapshot : null;
  }
}

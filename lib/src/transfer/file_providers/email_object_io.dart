import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../email/carrier_mail.dart' show maxCarrierMailBytes;
import 'provider.dart';

/// Both ports are pinned to one account and one authenticated descriptor.
/// Implementations must abort on cancellation and refuse session changes.
abstract interface class ObjectSmtp {
  /// Opaque local session identity. Replace on account/session change.
  Object get incarnation;

  /// Independently verify the full pinned descriptor, expiry, current account,
  /// recipient, membership and retention consent. No external I/O.
  bool permits(ProviderDescriptor descriptor);

  /// Under the account owner's durable namespace, authenticate [descriptor]
  /// again and atomically store an uncertain marker before returning true.
  /// Only the first owner of a full binding may succeed. Unknown, missing
  /// established, corrupt or full state must refuse. Never evict or erase a
  /// marker on cancellation, failure or acceptance. A retry or restart must
  /// consult the same owner even when this SMTP session has been replaced.
  Future<bool> reserve(ProviderDescriptor descriptor, Future<void> cancelled);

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

  /// The scheduler supplies the authenticated descriptor. The SMTP owner
  /// pins the account independently. No production reservation owner exists.
  Future<MailSubmission> send(
    ObjectSmtp smtp,
    Uint8List sealed, {
    required ProviderDescriptor descriptor,
  }) async {
    if (_readOnly ||
        !_begin() ||
        descriptor.length != _length ||
        descriptor.digest != _digest) {
      return MailSubmission.skipped;
    }
    final session = smtp.incarnation;
    bool current() =>
        _active &&
        smtp.permits(descriptor) &&
        identical(smtp.incarnation, session) &&
        !_stop.isCompleted;
    if (!current()) return MailSubmission.skipped;
    final bytes = await _verify(sealed);
    if (bytes == null || !current()) return MailSubmission.skipped;
    final message = await smtp.encode(bytes.asUnmodifiableView(), _stop.future);
    if (!current() || message.isEmpty || message.length > maxCarrierMailBytes) {
      return MailSubmission.skipped;
    }

    final frozen = Uint8List.fromList(message).asUnmodifiableView();
    var pending = true;
    var dispatched = false;
    // From here on a cancellation or refusal cannot establish absence of
    // an earlier handoff. No result grants receipt or cleanup authority.
    final stopped = _stop.future.then((_) => false);
    try {
      final won = await Future.any<bool>([
        smtp.reserve(descriptor, _stop.future),
        stopped,
      ]);
      if (!won || !current()) return MailSubmission.uncertain;
      final accepted = await Future.any<bool>([
        smtp
            .submit(
              frozen,
              _stop.future,
              authorize: () {
                if (!pending) return false;
                pending = false;
                dispatched = current();
                return dispatched;
              },
            )
            .then((_) => true),
        stopped,
      ]);
      return accepted && dispatched && current()
          ? MailSubmission.accepted
          : MailSubmission.uncertain;
    } catch (_) {
      return MailSubmission.uncertain;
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

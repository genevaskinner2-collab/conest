import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../email/carrier_mail.dart' show maxCarrierMailBytes;
import 'provider.dart';

/// Both ports are pinned to one account and one authenticated descriptor.
/// Implementations must abort on cancellation and refuse session changes.
abstract interface class ObjectSmtpSession {
  /// Opaque local session identity. Replace on account/session change.
  Object get incarnation;

  /// Independently verify the full pinned descriptor, expiry, current account,
  /// recipient, membership and retention consent. No external I/O.
  bool permits(ProviderDescriptor descriptor);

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

/// One selected, independently authenticated account. The vault adapter
/// attaches the reservation owner before this session may submit.
abstract interface class AccountSmtp implements ObjectSmtpSession {
  String get mailbox;
}

abstract interface class ObjectSmtp implements ObjectSmtpSession {
  /// Under the account owner's durable namespace, authenticate [descriptor]
  /// again and atomically store an uncertain marker before returning true.
  /// Only the first owner of a full binding may succeed. Unknown, missing
  /// established, corrupt or full state must refuse. Never evict or erase a
  /// marker on cancellation, failure or acceptance. A retry or restart must
  /// consult the same owner even when this SMTP session has been replaced.
  Future<bool> reserve(ProviderDescriptor descriptor, Future<void> cancelled);
}

abstract interface class ObjectImap {
  /// Replace on account/session change. Replace [selection] on every
  /// reconnect or mailbox selection, even for the same mailbox and UID.
  Object get incarnation;
  Object get selection;

  /// Independently match the full authenticated offer to the current
  /// account, mailbox, recipient, membership, consent and expiry. Local only.
  bool permits(ProviderDescriptor descriptor);

  /// At the last paced turn, call [authorize] once immediately before the
  /// pinned UID read, without yielding. On denial return null. Bound the
  /// read without marking, deleting or retrying the message.
  Future<Uint8List?> peek(
    int maxBytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  });

  /// Authenticate the same pinned object and bound output during decoding.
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
  EmailObjectIo(this._length, this._digest, this._allowed);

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
  /// pins the account independently across reservation and pacing.
  Future<MailSubmission> send(
    ObjectSmtp smtp,
    Uint8List sealed, {
    required ProviderDescriptor descriptor,
  }) async {
    if (!_begin() ||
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
                // The account guard can synchronously withdraw the separate
                // transfer grant. Check it again before issuing the command.
                dispatched =
                    current() &&
                    _active &&
                    identical(smtp.incarnation, session);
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

  Future<Uint8List?> fetch(
    ObjectImap imap, {
    required ProviderDescriptor descriptor,
  }) async {
    if (!_begin() ||
        descriptor.length != _length ||
        descriptor.digest != _digest) {
      return null;
    }
    final session = imap.incarnation;
    final selection = imap.selection;
    bool current() =>
        _active &&
        imap.permits(descriptor) &&
        _active &&
        identical(imap.incarnation, session) &&
        identical(imap.selection, selection) &&
        !_stop.isCompleted;
    if (!current()) return null;

    // One cancellation listener per single-use attempt, including stalled
    // reads and decoding. A late reply cannot escape the final policy check.
    final bytes = await Future.any<Uint8List?>([
      _read(imap, current),
      _stop.future.then<Uint8List?>((_) => null),
    ]);
    return bytes != null && current() ? bytes : null;
  }

  Future<Uint8List?> _read(ObjectImap imap, bool Function() current) async {
    var pending = true;
    var dispatched = false;
    final Uint8List? message;
    try {
      message = await imap.peek(
        maxCarrierMailBytes,
        _stop.future,
        authorize: () {
          if (!pending) return false;
          pending = false;
          dispatched = current();
          return dispatched;
        },
      );
    } finally {
      pending = false;
    }
    if (!dispatched ||
        !current() ||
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
    if (bytes == null || !current()) return null;
    return _verify(bytes);
  }
}

import 'dart:async';
import 'dart:typed_data';

import '../../email/carrier_mail.dart' show isPlausibleMailAddress;
import '../../storage.dart' show ProviderClaim, ProviderReservations;
import 'email_object_io.dart';
import 'provider.dart';
import 'provider_deadline.dart';

export 'provider_deadline.dart' show ProviderDeadline;

/// One optional handoff attached to a live, ordinary outbound file. Retiring
/// the file revokes the handoff even if its account or source is still busy.
abstract interface class RetainedSubmission {
  void cancel();
}

/// One disabled, direct-only submission of a sealed piece. The transfer owner
/// supplies the intended recipient independently of the signed offer. Group
/// offers need one shared upload, not a separate message for each recipient.
///
/// The SMTP owner must preserve its reservation across attempts and restarts.
/// Acceptance is a provider handoff only. No result grants authority to
/// retry, issue a delivery receipt or delete a remote copy.
final class ProviderSubmission implements RetainedSubmission {
  /// The trial transfer owner supplies a selected session and a handle
  /// bound to the same committed profile. No route is enabled by opening it.
  factory ProviderSubmission.vaultEmail({
    required ProviderDescriptor descriptor,
    required AccountSmtp account,
    required ProviderReservations reservations,
    required ProviderAccess access,
    required int Function() nowMs,
    String? transferScope,
    bool Function()? active,
  }) => ProviderSubmission.email(
    descriptor: descriptor,
    smtp: _ReservedSmtp(
      account,
      reservations,
      descriptor.binding,
      transferScope,
      active,
    ),
    access: access,
    nowMs: nowMs,
  );

  ProviderSubmission.email({
    required ProviderDescriptor descriptor,
    required ObjectSmtp smtp,
    required ProviderAccess access,
    required int Function() nowMs,
  }) : _descriptor = descriptor,
       _smtp = smtp,
       _account = smtp.incarnation,
       _access = access,
       _nowMs = nowMs;

  final ProviderDescriptor _descriptor;
  final ObjectSmtp _smtp;
  final Object _account;
  final ProviderAccess _access;
  final int Function() _nowMs;
  final _stop = Completer<void>();
  late final ProviderDeadline _deadline;
  EmailObjectIo? _active;
  bool _started = false;

  /// A file owner can also withdraw admission while its source is opening.
  Future<void> get stopped => _stop.future;

  bool _allowed() =>
      !_stop.isCompleted &&
      _deadline.current &&
      _descriptor.providerId == 'email' &&
      _descriptor.groupId == null &&
      _access.recipientId == _descriptor.recipientId &&
      _access.authenticates(_descriptor) &&
      _access.allowsRetention(_descriptor) &&
      identical(_account, _smtp.incarnation) &&
      _deadline.current &&
      !_stop.isCompleted;

  @override
  void cancel() {
    if (_stop.isCompleted) return;
    _stop.complete();
    _active?.cancel();
  }

  Future<MailSubmission> send(Uint8List sealed) async {
    // Claim before calling policy. A repeat cannot establish absence of
    // an earlier handoff or borrow acceptance from a different call.
    if (_started) return MailSubmission.uncertain;
    _started = true;
    if (_stop.isCompleted) return MailSubmission.skipped;
    Timer? timer;
    try {
      final deadline = ProviderDeadline.start(
        nowMs: _nowMs,
        sealedBytes: _descriptor.length,
        expiresAtMs: _descriptor.expiresAtMs,
      );
      if (deadline == null) return MailSubmission.skipped;
      _deadline = deadline;
      if (_smtp case _ReservedSmtp smtp) smtp.deadline = deadline;
      if (!_allowed()) {
        return _stop.isCompleted
            ? MailSubmission.uncertain
            : MailSubmission.skipped;
      }
      timer = deadline.arm(cancel);
      final io = _active = EmailObjectIo(
        _descriptor.length,
        _descriptor.digest,
        _allowed,
      );
      // Include stalled encoding in the deadline. The owner still owns
      // any unsettled reservation or issued command after cancellation.
      final result = await Future.any([
        io.send(_smtp, sealed, descriptor: _descriptor),
        _stop.future.then((_) => MailSubmission.uncertain),
      ]);
      if (_stop.isCompleted) return MailSubmission.uncertain;
      if (result == MailSubmission.accepted) {
        bool current() =>
            _allowed() && _smtp.permits(_descriptor) && _allowed();
        if (!current()) return MailSubmission.uncertain;
        if (_smtp case _ReservedSmtp smtp) {
          final claim = smtp.claim;
          if (claim == null) return MailSubmission.uncertain;
          final recorded = await Future.any([
            claim.acknowledge(permitted: current),
            _stop.future.then((_) => false),
          ]);
          if (!recorded || !current()) return MailSubmission.uncertain;
        }
      }
      return result;
    } catch (_) {
      return MailSubmission.uncertain;
    } finally {
      timer?.cancel();
      _active = null;
    }
  }
}

final class _ReservedSmtp implements ObjectSmtp {
  _ReservedSmtp(
    this.account,
    this.reservations,
    this.binding,
    this.scope,
    this.active,
  ) : incarnation = account.incarnation;

  final AccountSmtp account;
  final ProviderReservations reservations;
  final String binding;
  final String? scope;
  final bool Function()? active;
  ProviderClaim? claim;
  late final ProviderDeadline deadline;

  @override
  final Object incarnation;

  bool get _current {
    final mailbox = account.mailbox;
    return identical(incarnation, account.incarnation) &&
        reservations.currentFor(mailbox) &&
        isPlausibleMailAddress(mailbox.toLowerCase()) &&
        (active == null || active!()) &&
        deadline.current;
  }

  @override
  bool permits(ProviderDescriptor descriptor) =>
      descriptor.binding == binding &&
      _current &&
      account.permits(descriptor) &&
      _current;

  @override
  Future<bool> reserve(
    ProviderDescriptor descriptor,
    Future<void> cancelled,
  ) async {
    claim = await reservations.claim(
      descriptor,
      cancelled,
      permitted: () => permits(descriptor),
      scope: scope,
    );
    return claim != null;
  }

  @override
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled) =>
      account.encode(sealed, cancelled);

  @override
  Future<void> submit(
    Uint8List message,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) => account.submit(message, cancelled, authorize: authorize);
}

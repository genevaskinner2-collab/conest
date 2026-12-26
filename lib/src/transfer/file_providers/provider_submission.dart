import 'dart:async';
import 'dart:typed_data';

import 'email_object_io.dart';
import 'provider.dart';

/// One disabled, direct-only submission of a sealed piece. The transfer owner
/// supplies the intended recipient independently of the signed offer. Group
/// offers need one shared upload, not a separate message for each recipient.
///
/// The SMTP owner must preserve its reservation across attempts and restarts.
/// Acceptance is a provider handoff only. No result grants authority to
/// retry, issue a delivery receipt or delete a remote copy.
final class ProviderSubmission {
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
  EmailObjectIo? _active;
  bool _started = false;

  bool _allowed() =>
      !_stop.isCompleted &&
      _descriptor.providerId == 'email' &&
      _descriptor.groupId == null &&
      _access.recipientId == _descriptor.recipientId &&
      _access.authenticates(_descriptor) &&
      _access.allowsRetention(_descriptor) &&
      _nowMs() < _descriptor.expiresAtMs &&
      identical(_account, _smtp.incarnation) &&
      !_stop.isCompleted;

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
      if (!_allowed()) {
        return _stop.isCompleted
            ? MailSubmission.uncertain
            : MailSubmission.skipped;
      }
      final remaining = _descriptor.expiresAtMs - _nowMs();
      if (_stop.isCompleted) return MailSubmission.uncertain;
      if (remaining <= 0) return MailSubmission.skipped;
      timer = Timer(Duration(milliseconds: remaining.clamp(1, 60000)), cancel);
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
      if (result == MailSubmission.accepted &&
          (!_smtp.permits(_descriptor) || !_allowed())) {
        return MailSubmission.uncertain;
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

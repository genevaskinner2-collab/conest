import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'email_object_io.dart';
import 'provider.dart';

enum ProviderProgress { pending, cancelled, received }

/// One entry per object in the owner's trusted transfer journal. No bytes,
/// access grants or credentials. Interrupted reads restart from pending.
typedef ProviderCheckpoint = ({String binding, ProviderProgress progress});

// Only the two readers below may supply a private, digest-checked snapshot.
typedef _VerifiedRead =
    Future<Uint8List?> Function(_ReadAttempt attempt, bool Function() current);

final class _ReadAttempt {
  final stop = Completer<void>();
  void Function()? abort;

  void cancel() {
    if (stop.isCompleted) return;
    stop.complete();
    // A mailbox check may synchronously cancel just before dispatch.
    // Waiting for stop.future here would leave its grant open.
    abort?.call();
  }
}

/// Disabled until integrated by the transfer scheduler. A session owns one
/// object and at most one local receipt, never authority to delete remotely.
final class ProviderSession {
  ProviderSession({
    required ProviderDescriptor descriptor,
    required FileProvider provider,
    required ProviderAccess access,
    required int Function() nowMs,
    ProviderCheckpoint? resume,
  }) : this._(
         descriptor: descriptor,
         access: access,
         nowMs: nowMs,
         resume: resume,
         matches: () => provider.id == descriptor.providerId,
         permits: () =>
             !provider.retainsContent || access.allowsRetention(descriptor),
         read: (attempt, current) async {
           final result = await provider.fetch(descriptor, attempt.stop.future);
           if (result.length != descriptor.length || !current()) return null;

           // Never return the provider's mutable buffer. Hash large pieces
           // off the UI isolate and recheck policy before committing.
           final bytes = Uint8List.fromList(result);
           final hash = bytes.length <= 64 * 1024
               ? _digest(bytes)
               : await _backgroundDigest(bytes);
           return hash == descriptor.digest ? bytes : null;
         },
       );

  /// One selected mailbox for the lifetime of this session. A reconnect
  /// requires a new session and fresh authorization, even for the same UID.
  factory ProviderSession.email({
    required ProviderDescriptor descriptor,
    required ObjectImap imap,
    required ProviderAccess access,
    required int Function() nowMs,
    ProviderCheckpoint? resume,
  }) {
    final account = imap.incarnation;
    final selection = imap.selection;
    return ProviderSession._(
      descriptor: descriptor,
      access: access,
      nowMs: nowMs,
      resume: resume,
      matches: () => descriptor.providerId == 'email',
      permits: () =>
          access.allowsRetention(descriptor) &&
          imap.permits(descriptor) &&
          identical(imap.incarnation, account) &&
          identical(imap.selection, selection),
      read: (attempt, current) {
        // EmailObjectIo already snapshots and verifies the sealed piece.
        final io = EmailObjectIo(descriptor.length, descriptor.digest, current);
        attempt.abort = io.cancel;
        return io.fetch(imap, descriptor: descriptor);
      },
    );
  }

  ProviderSession._({
    required this.descriptor,
    required ProviderAccess access,
    required int Function() nowMs,
    required bool Function() matches,
    required bool Function() permits,
    required _VerifiedRead read,
    ProviderCheckpoint? resume,
  }) : _access = access,
       _nowMs = nowMs,
       _matches = matches,
       _permits = permits,
       _read = read,
       _progress = resume?.progress ?? ProviderProgress.pending {
    if (resume != null && resume.binding != descriptor.binding) {
      throw const FormatException('Checkpoint belongs to another object');
    }
  }

  final ProviderDescriptor descriptor;
  final bool Function() _matches;
  final bool Function() _permits;
  final _VerifiedRead _read;
  final ProviderAccess _access;
  final int Function() _nowMs;
  ProviderProgress _progress;
  _ReadAttempt? _reading;

  ProviderCheckpoint get checkpoint =>
      (binding: descriptor.binding, progress: _progress);

  bool get _allowed {
    final d = descriptor;
    return _matches() &&
        _nowMs() < d.expiresAtMs &&
        _access.recipientId == d.recipientId &&
        _access.authenticates(d) &&
        (d.groupId == null ||
            _access.isMember(d.groupId!, d.membershipId!, d.recipientId)) &&
        _permits();
  }

  String? get receipt => _progress == ProviderProgress.received && _allowed
      ? descriptor.binding
      : null;

  void cancel() {
    if (_progress != ProviderProgress.pending) return;
    _progress = ProviderProgress.cancelled;
    _reading?.cancel();
  }

  /// Call cancel on revocation. A provider that ignores cancellation cannot
  /// publish bytes or record a receipt after the session is retired.
  Future<Uint8List?> fetch() async {
    if (_progress != ProviderProgress.pending || _reading != null) return null;
    // Claim the read before consulting policy. A synchronous check can
    // cancel this session or try to schedule the same object again.
    final attempt = _reading = _ReadAttempt();
    final stop = attempt.stop;
    bool current() => !stop.isCompleted && _allowed && !stop.isCompleted;
    Timer? timer;
    try {
      if (!current()) return null;
      final remaining = descriptor.expiresAtMs - _nowMs();
      if (remaining <= 0 || stop.isCompleted) return null;
      // Offer expiry retires the session. A stalled transport only ends
      // this attempt, leaving the trusted checkpoint pending for restart.
      const limitMs = 60000;
      timer = remaining <= limitMs
          ? Timer(Duration(milliseconds: remaining), cancel)
          : Timer(const Duration(milliseconds: limitMs), attempt.cancel);
      final bytes = await Future.any<Uint8List?>([
        _read(attempt, current),
        stop.future.then<Uint8List?>((_) => null),
      ]);
      if (bytes == null || !current()) return null;
      _progress = ProviderProgress.received;
      return bytes;
    } finally {
      timer?.cancel();
      _reading = null;
    }
  }

  static String _digest(Uint8List bytes) => sha256.convert(bytes).toString();

  static Future<String> _backgroundDigest(Uint8List bytes) =>
      Isolate.run(() => _digest(bytes));
}

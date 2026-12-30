import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../attachment_block_worker.dart';
import '../../matrix_media.dart';
import '../../matrix_timeline.dart' show MatrixItemKind;
import '../../verified_cache_file.dart';
import '../attachment_block_header.dart';
import '../attachment_policy.dart';
import 'email_object_io.dart';
import 'provider.dart';
import 'provider_coordinator.dart';
import 'provider_digest.dart';
import 'xmpp_slot_owner.dart';
import 'xmpp_slot_read.dart';

part 'xmpp_blocks.dart';

enum ProviderProgress { pending, cancelled, received }

/// One entry per object in the owner's trusted transfer journal. No bytes,
/// access grants or credentials. Interrupted reads restart from pending.
typedef ProviderCheckpoint = ({String binding, ProviderProgress progress});

// Only readers in this library may supply a private, digest-checked snapshot.
typedef _VerifiedRead =
    Future<Uint8List?> Function(_ReadAttempt attempt, bool Function() current);

final class _ReadAttempt {
  _ReadAttempt(this.parts);
  final List<({int length, String digest})>? parts;
  final stop = Completer<void>();
  void Function()? abort;

  void cancel() {
    if (stop.isCompleted) return;
    stop.complete();
    // A policy check may synchronously cancel just before dispatch.
    // Waiting for stop.future here would leave its grant open.
    abort?.call();
  }
}

/// One position in an authenticated, locally selected direct transfer.
/// A position and plaintext digest require independent owner approval in
/// addition to the descriptor's binding of the sealed bytes.
final class RetainedPiece {
  const RetainedPiece({
    required this.index,
    required this.plainHashBase64,
    required this.descriptor,
    required this.source,
  });

  final int index;
  final String plainHashBase64;
  final ProviderDescriptor descriptor;
  final RetainedProviderSource source;
}

/// Bind exactly one selected source. Handles never grant retention,
/// authenticate an offer, or replace a missing account on reconnect.
final class RetainedProviderSource {
  RetainedProviderSource._(this._id, this._ownedBy, this._permits, this._read);

  final String _id;
  final bool Function(Object) _ownedBy;
  bool ownedBy(Object owner, String providerId) {
    try {
      return _id == providerId && _ownedBy(owner);
    } catch (_) {
      return false;
    }
  }

  final bool Function(ProviderDescriptor) _permits;
  final Future<Uint8List?> Function(
    ProviderDescriptor,
    int Function() nowMs,
    _ReadAttempt attempt,
    bool Function() current,
  )
  _read;

  /// Controller trials require the active local mail channel as the
  /// incarnation. A new IMAP selection still retires this grant.
  factory RetainedProviderSource.email(ObjectImap imap) {
    final account = imap.incarnation;
    final selection = imap.selection;
    return RetainedProviderSource._(
      'email',
      (owner) =>
          identical(owner, account) && identical(imap.incarnation, owner),
      (descriptor) =>
          imap.permits(descriptor) &&
          identical(imap.incarnation, account) &&
          identical(imap.selection, selection),
      (descriptor, _, attempt, current) {
        final io = EmailObjectIo(descriptor.length, descriptor.digest, current);
        attempt.abort = io.cancel;
        return io.fetch(imap, descriptor: descriptor);
      },
    );
  }

  /// Reuse an existing full-size cache entry only. The Matrix SDK's
  /// ordinary download buffers the whole response, and its sendFile posts
  /// a room message. Neither operation is a provider command.
  factory RetainedProviderSource.matrixCache({
    required MatrixRoomMedia media,
    required bool Function(MatrixRoomMedia, ProviderDescriptor)
    authenticatesMedia,
  }) => RetainedProviderSource._(
    'matrix',
    (owner) => identical(media.client, owner) && media.current,
    (descriptor) =>
        media.current &&
        media.item.kind == MatrixItemKind.file &&
        (media.item.sizeBytes == null ||
            media.item.sizeBytes == descriptor.length) &&
        authenticatesMedia(media, descriptor) &&
        media.current,
    (descriptor, _, attempt, current) async {
      try {
        final cached = await media.cachedOnly();
        if (cached == null || !current()) return null;
        final file = await cached.open();
        final Uint8List bytes;
        try {
          final length = descriptor.length;
          if (await file.length() != length || !current()) return null;
          bytes = Uint8List(length);
          var offset = 0;
          while (offset < length) {
            if (!current()) return null;
            final end = (offset + 65536).clamp(0, length);
            final read = await file.readInto(bytes, offset, end);
            if (read <= 0) return null;
            offset += read;
          }
          if (!current() || await file.readByte() != -1) return null;
        } finally {
          await file.close();
        }
        if (!current()) return null;
        final hash = bytes.length <= ProviderDigest.inlineLimit
            ? ProviderDigest.name(bytes)
            : await ProviderDigest.onWorker(bytes);
        return hash == descriptor.digest ? bytes : null;
      } on FileSystemException {
        return null;
      } on StateError {
        return null;
      }
    },
  );

  /// The independent offer owner must authenticate the complete GET URI
  /// including the query, current service, origin and recipient. A pending
  /// checkpoint never records a URL, a partial body or a session grant.
  factory RetainedProviderSource.xmpp({
    required XmppSlotOwner owner,
    required Uri slot,
    required bool Function(Uri, ProviderDescriptor) authenticatesSlot,
    required HttpClient Function() newClient,
    Future<Uint8List?> Function(
      Future<Uint8List?> Function() issue,
      Future<void> cancelled,
    )?
    pace,
  }) => RetainedProviderSource._(
    'xmpp',
    owner.ownedBy,
    (descriptor) =>
        descriptor.length <= owner.limit &&
        owner.current &&
        authenticatesSlot(slot, descriptor) &&
        owner.current,
    (descriptor, nowMs, attempt, current) {
      final io = XmppSlotRead(
        newClient,
        nowMs: nowMs,
        allows: (url, object) =>
            identical(object, descriptor) && url == slot && current(),
      );
      attempt.abort = io.cancel;
      Future<Uint8List?> issue() => io.fetch(
        slot,
        descriptor: descriptor,
        advertisedLimit: owner.limit,
        parts: attempt.parts,
      );
      return pace == null ? issue() : pace(issue, attempt.stop.future);
    },
  );
}

/// One verified object in the retained transfer scheduler. Its local
/// receipt cannot establish file delivery or authorize remote deletion.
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
           final hash = bytes.length <= ProviderDigest.inlineLimit
               ? ProviderDigest.name(bytes)
               : await ProviderDigest.onWorker(bytes);
           return hash == descriptor.digest ? bytes : null;
         },
       );

  /// One selected mailbox for the lifetime of this session. A reconnect
  /// requires a new session and fresh authorization, even for the same UID.
  ProviderSession.email({
    required ProviderDescriptor descriptor,
    required ObjectImap imap,
    required ProviderAccess access,
    required int Function() nowMs,
    ProviderCheckpoint? resume,
  }) : this.retained(
         descriptor: descriptor,
         source: RetainedProviderSource.email(imap),
         access: access,
         nowMs: nowMs,
         resume: resume,
       );

  ProviderSession.retained({
    required ProviderDescriptor descriptor,
    required RetainedProviderSource source,
    required ProviderAccess access,
    required int Function() nowMs,
    ProviderCheckpoint? resume,
  }) : this._(
         descriptor: descriptor,
         access: access,
         nowMs: nowMs,
         resume: resume,
         matches: () => descriptor.providerId == source._id,
         permits: () =>
             access.allowsRetention(descriptor) && source._permits(descriptor),
         read: (attempt, current) =>
             source._read(descriptor, nowMs, attempt, current),
       );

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
       _phase = switch (resume?.progress) {
         ProviderProgress.cancelled => ProviderReadPhase.cancelled,
         ProviderProgress.received => ProviderReadPhase.received,
         _ => ProviderReadPhase.pending,
       } {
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
  ProviderReadPhase _phase;
  int _observedMs = 0;
  _ReadAttempt? _reading;

  ProviderCheckpoint get checkpoint => (
    binding: descriptor.binding,
    progress: switch (_phase) {
      ProviderReadPhase.pending ||
      ProviderReadPhase.reading => ProviderProgress.pending,
      ProviderReadPhase.cancelled => ProviderProgress.cancelled,
      ProviderReadPhase.received => ProviderProgress.received,
    },
  );

  bool _advance(ProviderReadEvent event, {int? deadline, int? at}) {
    final now = deadline == null ? 0 : at ?? _nowMs();
    final previous = _observedMs;
    // Keep an observed expiry even if the system clock later goes back.
    if (now > previous) _observedMs = now;
    final next = ProviderCoordinator.advanceRead(
      _phase,
      event,
      observedMs: deadline == null ? 0 : previous,
      nowMs: now,
      deadlineMs: deadline ?? 0,
    );
    if (next == null) return false;
    _phase = next;
    return true;
  }

  bool _allowed(int deadline, ProviderReadEvent action) {
    final d = descriptor;
    final check = action == ProviderReadEvent.receipt
        ? ProviderReadEvent.receipt
        : ProviderReadEvent.check;
    // The host may synchronously cancel or cross a deadline during policy.
    // Recheck on return before publishing either bytes or a local receipt.
    return _matches() &&
        _advance(check, deadline: deadline) &&
        _access.recipientId == d.recipientId &&
        _access.authenticates(d) &&
        (d.groupId == null ||
            _access.isMember(d.groupId!, d.membershipId!, d.recipientId)) &&
        _permits() &&
        _advance(action, deadline: deadline);
  }

  String? get receipt =>
      _phase == ProviderReadPhase.received &&
          _allowed(descriptor.expiresAtMs, ProviderReadEvent.receipt)
      ? descriptor.binding
      : null;

  void cancel() {
    if (_advance(ProviderReadEvent.cancel)) _reading?.cancel();
  }

  /// Call cancel on revocation. A provider that ignores cancellation cannot
  /// publish bytes or record a receipt after the session is retired.
  Future<Uint8List?> fetch() => _fetch(null);

  Future<Uint8List?> _fetch(List<({int length, String digest})>? parts) async {
    // Claim the read before consulting policy. A synchronous check can
    // cancel this session or try to schedule the same object again.
    if (!_advance(ProviderReadEvent.claim)) return null;
    final attempt = _reading = _ReadAttempt(parts);
    final stop = attempt.stop;
    Timer? timer;
    try {
      final opened = _nowMs();
      final expires = descriptor.expiresAtMs;
      if (!_advance(ProviderReadEvent.check, deadline: expires, at: opened)) {
        return null;
      }
      final window = ProviderCoordinator.plan(
        sealedBytes: descriptor.length,
        remainingMs: expires - opened,
      );
      if (window == null) return null;
      final deadline = opened + window.timeoutMs;
      bool current([ProviderReadEvent action = ProviderReadEvent.check]) =>
          identical(attempt, _reading) &&
          !stop.isCompleted &&
          _allowed(deadline, action) &&
          !stop.isCompleted;
      if (!current()) return null;
      // Offer expiry retires the session. A stalled transport only ends
      // this attempt, leaving the trusted checkpoint pending for restart.
      timer = Timer(
        Duration(milliseconds: deadline - _observedMs),
        deadline == expires ? cancel : attempt.cancel,
      );
      final bytes = await Future.any<Uint8List?>([
        _read(attempt, current),
        stop.future.then<Uint8List?>((_) => null),
      ]);
      if (bytes == null || !current(ProviderReadEvent.commit)) return null;
      return bytes;
    } finally {
      timer?.cancel();
      _advance(ProviderReadEvent.release);
      _reading = null;
    }
  }
}

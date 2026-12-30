import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'provider.dart';
import 'provider_coordinator.dart';
import 'provider_digest.dart';

/// Dormant, single-use GET. A fresh reader requires fresh authorization.
/// Cancel on revocation. No slot URL or partial bytes enter a checkpoint.
final class XmppSlotRead {
  XmppSlotRead(this._newClient, {required this.allows, required this.nowMs});

  /// Match the exact authenticated descriptor and entire slot including
  /// query to the current account, recipient, membership, retention consent,
  /// approved origin and current discovered limit. In-memory checks only.
  final bool Function(Uri slot, ProviderDescriptor descriptor) allows;
  final int Function() nowMs;

  /// Dedicated client without cookies or upload credentials.
  final HttpClient Function() _newClient;
  HttpClient? _client;
  final _stop = Completer<void>();
  bool _started = false;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
    _close();
  }

  void _close() {
    final client = _client;
    _client = null;
    client?.close(force: true);
  }

  static const _timeout = Duration(seconds: 20);

  Future<Uint8List?> fetch(
    Uri slot, {
    required ProviderDescriptor descriptor,
    required int advertisedLimit,
    List<({int length, String digest})>? parts,
  }) async {
    if (_started || _stop.isCompleted) return null;
    _started = true;
    final opened = nowMs();
    final remaining = descriptor.expiresAtMs - opened;
    if (descriptor.providerId != 'xmpp' ||
        slot.scheme != 'https' ||
        slot.host.isEmpty ||
        slot.userInfo.isNotEmpty ||
        slot.hasFragment ||
        slot.toString().length > 8192 ||
        descriptor.length > advertisedLimit ||
        remaining <= 0) {
      return null;
    }

    // A queued timer may run after a ready GET or a completed body.
    // Enforce the same cutoff synchronously before dispatch and publication.
    final timeoutMs = remaining.clamp(1, _timeout.inMilliseconds);
    final inTime = ProviderCoordinator.reviewDeadline(
      openedMs: opened,
      expiresAtMs: opened + timeoutMs,
    );
    bool authorized() =>
        !_stop.isCompleted &&
        allows(slot, descriptor) &&
        inTime(nowMs()) &&
        !_stop.isCompleted;

    final deadline = Timer(Duration(milliseconds: timeoutMs), cancel);
    try {
      if (!authorized()) return null;
      final bytes = await Future.any<Uint8List?>([
        _read(slot, descriptor, authorized, parts),
        _stop.future.then((_) => null),
      ]);
      return bytes != null && authorized() ? bytes : null;
    } on StateError {
      // A retired client may reject a pending open or a late body read.
      return null;
    } on Exception {
      // Transport failures may contain private slot addresses.
      return null;
    } finally {
      deadline.cancel();
      cancel();
    }
  }

  Future<Uint8List?> _read(
    Uri slot,
    ProviderDescriptor descriptor,
    bool Function() authorized,
    List<({int length, String digest})>? parts,
  ) async {
    final client = _client = _newClient();
    if (_stop.isCompleted) return null;
    client.autoUncompress = false;
    if (!authorized()) return null;
    final request = await client.getUrl(slot);
    if (_stop.isCompleted) return null;
    request.followRedirects = false;
    if (!authorized()) return null;
    final response = await request.close();
    if (!authorized() || response.statusCode != HttpStatus.ok) return null;
    final length = descriptor.length;
    final size = response.contentLength;
    if (size != -1 && size != length) return null;

    final bytes = Uint8List(length);
    var offset = 0;
    await for (final chunk in response) {
      if (!authorized() || chunk.isEmpty || chunk.length > length - offset) {
        return null;
      }
      bytes.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }
    if (!authorized() || offset != length) return null;
    _close();
    if (parts != null) {
      final valid = await ProviderDigest.matchesPieces(
        bytes,
        descriptor.digest,
        parts,
      );
      return valid ? bytes : null;
    }
    final hash = length <= ProviderDigest.inlineLimit
        ? ProviderDigest.name(bytes)
        : await ProviderDigest.onWorker(bytes);
    return hash == descriptor.digest ? bytes : null;
  }
}

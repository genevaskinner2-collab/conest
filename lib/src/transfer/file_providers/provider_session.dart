import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'provider.dart';

enum ProviderProgress { pending, cancelled, received }

/// One entry per object in the owner's trusted transfer journal. No bytes,
/// access grants or credentials. Interrupted reads restart from pending.
typedef ProviderCheckpoint = ({String binding, ProviderProgress progress});

/// Disabled until integrated by the transfer scheduler. A session owns one
/// object and at most one local receipt, never authority to delete remotely.
final class ProviderSession {
  ProviderSession({
    required this.descriptor,
    required FileProvider provider,
    required ProviderAccess access,
    required int Function() nowMs,
    ProviderCheckpoint? resume,
  }) : _provider = provider,
       _access = access,
       _nowMs = nowMs,
       _progress = resume?.progress ?? ProviderProgress.pending {
    if (resume != null && resume.binding != descriptor.binding) {
      throw const FormatException('Checkpoint belongs to another object');
    }
  }

  final ProviderDescriptor descriptor;
  final FileProvider _provider;
  final ProviderAccess _access;
  final int Function() _nowMs;
  ProviderProgress _progress;
  Completer<void>? _reading;

  ProviderCheckpoint get checkpoint =>
      (binding: descriptor.binding, progress: _progress);

  bool get _allowed {
    final d = descriptor;
    return _provider.id == d.providerId &&
        _nowMs() < d.expiresAtMs &&
        _access.recipientId == d.recipientId &&
        _access.authenticates(d) &&
        (d.groupId == null ||
            _access.isMember(d.groupId!, d.membershipId!, d.recipientId)) &&
        (!_provider.retainsContent || _access.allowsRetention(d));
  }

  String? get receipt => _progress == ProviderProgress.received && _allowed
      ? descriptor.binding
      : null;

  void cancel() {
    if (_progress != ProviderProgress.pending) return;
    _progress = ProviderProgress.cancelled;
    _reading?.complete();
  }

  /// Call cancel on revocation. A provider that ignores cancellation cannot
  /// publish bytes or record a receipt after the session is retired.
  Future<Uint8List?> fetch() async {
    if (_progress != ProviderProgress.pending ||
        _reading != null ||
        !_allowed) {
      return null;
    }
    final remaining = descriptor.expiresAtMs - _nowMs();
    if (remaining <= 0) return null;
    final stop = _reading = Completer<void>();
    final timer = Timer(Duration(milliseconds: remaining), cancel);
    try {
      final result = await Future.any<Uint8List?>([
        _provider.fetch(descriptor, stop.future),
        stop.future.then<Uint8List?>((_) => null),
      ]);
      if (result == null ||
          result.length != descriptor.length ||
          stop.isCompleted ||
          !_allowed) {
        return null;
      }

      // Never return the provider's mutable buffer. Hash large pieces off
      // the UI isolate and recheck live policy after the asynchronous work.
      final bytes = Uint8List.fromList(result);
      final hash = bytes.length <= 64 * 1024
          ? _digest(bytes)
          : await _backgroundDigest(bytes);
      if (hash != descriptor.digest || stop.isCompleted || !_allowed) {
        return null;
      }
      _progress = ProviderProgress.received;
      return bytes;
    } finally {
      timer.cancel();
      _reading = null;
    }
  }

  static String _digest(Uint8List bytes) => sha256.convert(bytes).toString();

  static Future<String> _backgroundDigest(Uint8List bytes) =>
      Isolate.run(() => _digest(bytes));
}

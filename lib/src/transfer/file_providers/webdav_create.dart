import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Local capability pinned to one account and one owned HTTPS collection.
/// The owner authenticates the binding, length and digest together. Never
/// restore this grant from remote metadata or from a saved upload result.
abstract interface class OwnedDavCollection {
  bool allows(String binding, int length, String digest);

  /// Send one PUT to the direct child named by [binding]. No redirects,
  /// retries or URL overrides. Abort on cancellation and return HTTP status.
  /// After any wait, call [authorize] once immediately before issuing the
  /// request. Abort on denial. Do not yield between approval and dispatch.
  Future<int> put(
    String binding,
    Uint8List sealed, {
    required String ifNoneMatch,
    required Future<void> cancelled,
    required bool Function() authorize,
  });
}

/// A conflict proves neither ownership nor content. Reconcile uncertain
/// writes before retrying. No outcome grants deletion rights.
enum DavCreation { skipped, created, conflict, uncertain }

/// Dormant, single-use creation of one sealed piece. The transfer owner
/// must cancel on expiry, revocation or account change.
final class DavPieceCreate {
  DavPieceCreate(this._collection);

  final OwnedDavCollection _collection;
  final _stop = Completer<void>();
  bool _started = false;

  void cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  static bool _valid(String value) =>
      value.length == 64 && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  static Future<String> _digest(Uint8List bytes) =>
      Isolate.run(() => sha256.convert(bytes).toString());

  Future<DavCreation> create(String binding, Uint8List sealed) async {
    if (_started ||
        _stop.isCompleted ||
        !_valid(binding) ||
        sealed.isEmpty ||
        sealed.length > 4 * 1024 * 1024) {
      return DavCreation.skipped;
    }
    _started = true;
    final bytes = Uint8List.fromList(sealed).asUnmodifiableView();
    final digest = await _digest(bytes);
    bool authorized() =>
        !_stop.isCompleted &&
        _collection.allows(binding, bytes.length, digest) &&
        !_stop.isCompleted;

    var pending = true;
    var approved = false;
    bool authorizePut() {
      if (!pending) return false;
      pending = false;
      approved = authorized();
      return approved;
    }

    var attempted = false;
    try {
      if (!authorized()) return DavCreation.skipped;
      attempted = true;
      final status = await Future.any<int?>([
        _collection.put(
          binding,
          bytes,
          ifNoneMatch: '*',
          cancelled: _stop.future,
          authorize: authorizePut,
        ),
        _stop.future.then((_) => null),
      ]);
      if (!approved || !authorized()) return DavCreation.uncertain;
      return switch (status) {
        201 => DavCreation.created,
        412 => DavCreation.conflict,
        _ => DavCreation.uncertain,
      };
    } on Exception {
      // Grant errors can contain private collection URLs. Once PUT starts,
      // only reconciliation can resolve a missing or untrusted result.
      return attempted ? DavCreation.uncertain : DavCreation.skipped;
    } finally {
      pending = false;
    }
  }
}

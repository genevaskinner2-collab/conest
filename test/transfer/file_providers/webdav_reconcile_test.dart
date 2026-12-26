import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/webdav_reconcile.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

final _key = 'ab' * 32;
final _digest = sha256.convert([1, 2, 3]).toString();

class _Grant implements DavReadGrant {
  bool live = true;
  void Function(int)? onCheck;
  int checks = 0;
  int reads = 0;
  final response = Completer<int>();
  late Future<void> stop;
  late bool Function(Uint8List) send;

  @override
  bool allows(String binding, int length, String digest) {
    checks++;
    onCheck?.call(checks);
    return live && binding == _key && length == 3 && digest == _digest;
  }

  @override
  Future<int> getPiece(
    String binding,
    bool Function(Uint8List) accept,
    Future<void> cancelled,
  ) {
    expect(live, isTrue);
    expect(binding, _key);
    expect(++reads, 1);
    send = accept;
    stop = cancelled;
    return response.future;
  }
}

Future<bool> _check(_Grant grant) =>
    DavReconciliation(grant).matches(_key, 3, _digest);

void main() {
  test('checks fields before looking up a grant', () async {
    final grant = _Grant();
    for (final key in ['../x', 'https://x', _key.toUpperCase()]) {
      final op = DavReconciliation(grant);
      expect(await op.matches(key, 3, _digest), isFalse);
    }
    for (final size in [0, -1, 4 * 1024 * 1024 + 1]) {
      final op = DavReconciliation(grant);
      expect(await op.matches(_key, size, _digest), isFalse);
    }
    expect(await DavReconciliation(grant).matches(_key, 3, ''), isFalse);
    expect(grant.checks, 0);
    expect(grant.reads, 0);
  });

  test('refuses another binding before GET', () async {
    final grant = _Grant();
    final op = DavReconciliation(grant);
    expect(await op.matches('cd' * 32, 3, _digest), isFalse);
    expect(grant.reads, 0);
  });

  test('checks the complete object despite buffer reuse', () async {
    final grant = _Grant();
    final op = DavReconciliation(grant);
    final pending = op.matches(_key, 3, _digest);
    expect(await op.matches(_key, 3, _digest), isFalse);
    final buffer = Uint8List.fromList([1, 2]);
    expect(grant.send(buffer), isTrue);
    buffer[0] = 3;
    expect(grant.send(Uint8List.sublistView(buffer, 0, 1)), isTrue);
    grant.response.complete(200);
    expect(await pending, isTrue);
    expect(grant.checks, 4);
    expect(grant.send(buffer), isFalse);
  });

  test('aborts on trailing bytes even if GET stalls', () async {
    final grant = _Grant();
    final pending = _check(grant);
    expect(grant.send(Uint8List.fromList([1, 2, 3])), isTrue);
    expect(grant.send(Uint8List(1)), isFalse);
    await grant.stop;
    expect(await pending, isFalse);
    grant.response.complete(200);
  });

  test('rejects short or corrupt bodies', () async {
    for (final length in [2, 3]) {
      final grant = _Grant();
      final pending = _check(grant);
      grant.send(Uint8List(length));
      grant.response.complete(200);
      expect(await pending, isFalse);
    }
  });

  test('matching bytes cannot override HTTP status', () async {
    for (final status in [206, 301, 307, 401, 404, 500]) {
      final grant = _Grant();
      final pending = _check(grant);
      grant.send(Uint8List.fromList([1, 2, 3]));
      grant.response.complete(status);
      expect(await pending, isFalse);
    }
  });

  test('cancellation inside the first approval prevents GET', () async {
    final grant = _Grant();
    final op = DavReconciliation(grant);
    grant.onCheck = (_) => op.cancel();
    expect(await op.matches(_key, 3, _digest), isFalse);
    expect(grant.reads, 0);
  });

  test('final approval cannot revive a cancelled match', () async {
    final grant = _Grant();
    final op = DavReconciliation(grant);
    grant.onCheck = (count) {
      if (count == 3) op.cancel();
    };
    final bytes = Uint8List.fromList([1, 2, 3]);
    final pending = op.matches(_key, 3, _digest);
    expect(grant.send(bytes), isTrue);
    grant.response.complete(200);
    expect(await pending, isFalse);
    expect(grant.checks, 3);
    expect(grant.send(bytes), isFalse);
    expect(await op.matches(_key, 3, _digest), isFalse);
    expect(grant.reads, 1);

    final fresh = _Grant();
    final retry = _check(fresh);
    expect(fresh.send(bytes), isTrue);
    fresh.response.complete(200);
    expect(await retry, isTrue);
  });

  test('revocation invalidates a successful response', () async {
    final grant = _Grant();
    final pending = _check(grant);
    grant.send(Uint8List.fromList([1, 2, 3]));
    grant.live = false;
    grant.response.complete(200);
    expect(await pending, isFalse);
    expect(grant.checks, 3);
  });

  test('withdrawal between chunks stops a stalled GET', () async {
    final grant = _Grant();
    final pending = _check(grant);
    expect(grant.send(Uint8List.fromList([1])), isTrue);
    grant.live = false;
    expect(grant.send(Uint8List.fromList([2, 3])), isFalse);
    grant.live = true;
    expect(grant.send(Uint8List.fromList([2, 3])), isFalse);
    await grant.stop;
    expect(await pending, isFalse);
    grant.response.complete(200);
  });

  test('a grant lookup failure inside a chunk retires the stream', () async {
    final grant = _Grant();
    final pending = _check(grant);
    grant.onCheck = (_) => throw Exception('collection URL');
    expect(grant.send(Uint8List(1)), isFalse);
    grant.onCheck = null;
    expect(grant.send(Uint8List(1)), isFalse);
    expect(await pending, isFalse);
    grant.response.complete(200);
  });

  test('cancellation inside a chunk check overrides approval', () async {
    final grant = _Grant();
    final op = DavReconciliation(grant);
    final pending = op.matches(_key, 3, _digest);
    grant.onCheck = (_) => op.cancel();
    expect(grant.send(Uint8List(1)), isFalse);
    expect(await pending, isFalse);
    grant.response.complete(200);
  });

  test('cancellation discards partial bytes across restart', () async {
    final grant = _Grant();
    final op = DavReconciliation(grant);
    final pending = op.matches(_key, 3, _digest);
    grant.send(Uint8List.fromList([1]));
    op.cancel();
    await grant.stop;
    expect(await pending, isFalse);
    grant.response.completeError(Exception('late failure'));
    final fresh = _Grant();
    final retry = _check(fresh);
    fresh.send(Uint8List.fromList([2, 3]));
    fresh.response.complete(200);
    expect(await retry, isFalse);
  });
}

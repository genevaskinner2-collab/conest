import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/webdav_create.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

final _key = 'ab' * 32;
Uint8List _piece() => Uint8List.fromList([1, 2, 3]);

class _Collection implements OwnedDavCollection {
  final entered = Completer<void>();
  final result = Completer<int>();
  late Future<void> stop;
  bool granted = true;
  void Function(int)? onCheck;
  int checks = 0;
  int writes = 0;
  Completer<void>? release;
  late bool Function() lastCheck;
  bool bypass = false;

  @override
  bool allows(String binding, int length, String digest) {
    checks++;
    onCheck?.call(checks);
    return granted &&
        binding == _key &&
        length == 3 &&
        digest == sha256.convert(_piece()).toString();
  }

  @override
  Future<int> put(
    String binding,
    Uint8List sealed, {
    required String ifNoneMatch,
    required Future<void> cancelled,
    required bool Function() authorize,
  }) async {
    expect(granted, isTrue);
    expect(binding, _key);
    expect(sealed, _piece());
    expect(() => sealed[0] = 9, throwsUnsupportedError);
    expect(ifNoneMatch, '*');
    lastCheck = authorize;
    stop = cancelled;
    entered.complete();
    if (release != null) await release!.future;
    if (bypass) return 201;
    if (!authorize()) throw Exception('denied');
    expect(++writes, 1);
    return result.future;
  }
}

void main() {
  test('invalid keys and sizes never reach the collection', () async {
    final dir = _Collection();
    for (final key in ['../x', 'https://x', _key.toUpperCase(), '$_key/']) {
      final op = DavPieceCreate(dir);
      expect(await op.create(key, _piece()), DavCreation.skipped);
    }
    for (final size in [0, 4 * 1024 * 1024 + 1]) {
      final op = DavPieceCreate(dir);
      expect(await op.create(_key, Uint8List(size)), DavCreation.skipped);
    }
    expect(dir.checks, 0);
    expect(dir.writes, 0);
  });

  test('refuses another binding or a mismatched digest', () async {
    final dir = _Collection();
    final other = DavPieceCreate(dir);
    expect(await other.create('cd' * 32, _piece()), DavCreation.skipped);
    final op = DavPieceCreate(dir);
    expect(await op.create(_key, Uint8List(3)), DavCreation.skipped);
    expect(dir.writes, 0);
  });

  test('snapshots bytes and submits exactly one conditional PUT', () async {
    final dir = _Collection();
    final op = DavPieceCreate(dir);
    final bytes = _piece();
    final pending = op.create(_key, bytes);
    bytes[0] = 9;
    expect(await op.create(_key, _piece()), DavCreation.skipped);
    await dir.entered.future;
    expect(dir.lastCheck(), isFalse);
    dir.result.complete(201);
    expect(await pending, DavCreation.created);
    expect(dir.checks, 3);
    expect(dir.lastCheck(), isFalse);
  });

  test('restart against an existing piece reports a conflict', () async {
    final dir = _Collection();
    dir.result.complete(412);
    final op = DavPieceCreate(dir);
    expect(await op.create(_key, _piece()), DavCreation.conflict);
    expect(dir.writes, 1);
  });

  test('redirects and ambiguous responses never count as creation', () async {
    for (final status in [200, 202, 204, 307, 308, 500]) {
      final dir = _Collection();
      dir.result.complete(status);
      final op = DavPieceCreate(dir);
      expect(await op.create(_key, _piece()), DavCreation.uncertain);
      expect(dir.writes, 1);
    }
  });

  for (final check in [1, 2, 3]) {
    final expected = check == 1 ? DavCreation.skipped : DavCreation.uncertain;

    test('grant lookup failure at check $check stays local', () async {
      final dir = _Collection();
      dir.onCheck = (count) {
        if (count == check) throw Exception('private collection URL');
      };
      dir.result.complete(201);
      final op = DavPieceCreate(dir);
      expect(await op.create(_key, _piece()), expected);
      expect(await op.create(_key, _piece()), DavCreation.skipped);
      expect(dir.writes, check == 3 ? 1 : 0);
    });

    test('cancellation inside grant check $check overrides approval', () async {
      for (final status in [201, 412]) {
        final dir = _Collection();
        final op = DavPieceCreate(dir);
        dir.onCheck = (count) {
          if (count == check) op.cancel();
        };
        dir.result.complete(status);
        expect(await op.create(_key, _piece()), expected);
        expect(dir.writes, check == 3 ? 1 : 0);
      }
    });
  }

  test('revocation while queued prevents the PUT', () async {
    final dir = _Collection();
    final gate = dir.release = Completer<void>();
    final pending = DavPieceCreate(dir).create(_key, _piece());
    await dir.entered.future;
    expect(dir.writes, 0);
    dir.granted = false;
    gate.complete();
    dir.result.complete(201);
    expect(await pending, DavCreation.uncertain);
    expect(dir.writes, 0);
    dir.granted = true;
    expect(dir.lastCheck(), isFalse);
  });

  test('cancel while queued blocks a late handoff', () async {
    final dir = _Collection();
    final gate = dir.release = Completer<void>();
    final op = DavPieceCreate(dir);
    final pending = op.create(_key, _piece());
    await dir.entered.future;
    op.cancel();
    expect(await pending, DavCreation.uncertain);
    gate.complete();
    dir.result.complete(201);
    await Future<void>.delayed(Duration.zero);
    expect(dir.writes, 0);
    expect(dir.lastCheck(), isFalse);
  });

  test('a 201 without authorization cannot certify creation', () async {
    final dir = _Collection()..bypass = true;
    final result = await DavPieceCreate(dir).create(_key, _piece());
    expect(result, DavCreation.uncertain);
    expect(dir.lastCheck(), isFalse);
    expect(dir.writes, 0);
  });

  test('cancel before dispatch prevents a write', () async {
    final dir = _Collection();
    final op = DavPieceCreate(dir);
    final pending = op.create(_key, _piece());
    op.cancel();
    expect(await pending, DavCreation.skipped);
    expect(dir.writes, 0);
  });

  test('cancel releases a stalled PUT and absorbs late errors', () async {
    final dir = _Collection();
    final op = DavPieceCreate(dir);
    final pending = op.create(_key, _piece());
    await dir.entered.future;
    op.cancel();
    op.cancel();
    await dir.stop;
    expect(await pending, DavCreation.uncertain);
    dir.result.completeError(Exception('late failure'));
    dir.granted = false;
    final restart = DavPieceCreate(dir);
    expect(await restart.create(_key, _piece()), DavCreation.skipped);
    expect(dir.writes, 1);
  });

  test('lost response or revoked grant leaves outcome uncertain', () async {
    for (final revoke in [true, false]) {
      final dir = _Collection();
      final pending = DavPieceCreate(dir).create(_key, _piece());
      await dir.entered.future;
      if (revoke) {
        dir.granted = false;
        dir.result.complete(201);
      } else {
        dir.result.completeError(Exception('lost response'));
      }
      expect(await pending, DavCreation.uncertain);
    }
  });
}

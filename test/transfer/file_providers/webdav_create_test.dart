import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/owned_piece.dart';
import 'package:conest/src/transfer/file_providers/webdav_create.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

ProviderDescriptor _offer({
  String recipient = 'peer',
  int length = 3,
  String? digest,
}) => ProviderDescriptor(
  providerId: 'webdav',
  transferId: 'transfer',
  objectId: 'piece',
  recipientId: recipient,
  length: length,
  digest: digest ?? _digest,
  expiresAtMs: 90000,
);
final _descriptor = _offer();
final _digest = sha256.convert([1, 2, 3]).toString();
final _key = _descriptor.binding;
Uint8List _piece() => Uint8List.fromList([1, 2, 3]);

class _Collection implements OwnedDavCollection {
  final entered = Completer<void>();
  final result = Completer<int>();
  late Future<void> stop;
  bool granted = true;
  void Function(int)? onCheck;
  int checks = 0;
  int writes = 0;
  late bool Function() lastCheck;
  bool bypass = false;
  bool stage = false;
  Completer<void>? release;

  @override
  int nowMs() => now;
  int now = 0;

  @override
  bool allows(ProviderDescriptor descriptor) {
    final binding = descriptor.binding;
    final length = descriptor.length;
    final digest = descriptor.digest;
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
    if (!granted) throw StateError('not granted');
    if (binding != _key) throw StateError('wrong binding');
    if (sha256.convert(sealed).toString() != _digest) {
      throw StateError('wrong bytes');
    }
    try {
      sealed[0] = 9;
      throw StateError('mutable');
    } on UnsupportedError {
      /* Expected. */
    }
    if (ifNoneMatch != '*') throw StateError('unsafe overwrite');
    lastCheck = authorize;
    stop = cancelled;
    entered.complete();
    if (release != null) await release!.future;
    if (!stage && !bypass) {
      if (!authorize()) throw Exception('denied');
      if (++writes != 1) throw StateError('multiple writes');
    }
    return result.future;
  }
}

void main() {
  test('invalid keys and sizes never reach the collection', () async {
    final dir = _Collection();
    for (final alias in ['../x', 'a/b', 'bad\n', 'https://x']) {
      expect(() => _offer(recipient: alias), throwsFormatException);
    }
    for (final length in [0, -1, 4194305]) {
      expect(() => _offer(length: length), throwsFormatException);
    }
    expect(() => _offer(digest: ''), throwsFormatException);
    expect(dir.checks, 0);
    expect(dir.writes, 0);
  });

  test('refuses another binding or a mismatched digest', () async {
    final dir = _Collection();
    final other = DavPieceCreate(dir);
    expect(
      await other.create(_offer(recipient: 'other'), _piece()),
      PieceCreation.skipped,
    );
    final op = DavPieceCreate(dir);
    expect(await op.create(_descriptor, Uint8List(3)), PieceCreation.skipped);
    expect(dir.writes, 0);
  });

  test('snapshots bytes and submits exactly one conditional PUT', () async {
    final dir = _Collection();
    final op = DavPieceCreate(dir);
    final bytes = _piece();
    final pending = op.create(_descriptor, bytes);
    bytes[0] = 9;
    expect(await op.create(_descriptor, _piece()), PieceCreation.skipped);
    await dir.entered.future;
    dir.result.complete(201);
    expect(await pending, PieceCreation.created);
    expect(dir.checks, 3);
  });

  test('restart against an existing piece reports a conflict', () async {
    final dir = _Collection();
    dir.result.complete(412);
    final op = DavPieceCreate(dir);
    expect(await op.create(_descriptor, _piece()), PieceCreation.conflict);
    expect(dir.writes, 1);
  });

  test('redirects and ambiguous responses never count as creation', () async {
    for (final status in [200, 202, 204, 307, 308, 500]) {
      final dir = _Collection();
      dir.result.complete(status);
      final op = DavPieceCreate(dir);
      expect(await op.create(_descriptor, _piece()), PieceCreation.uncertain);
      expect(dir.writes, 1);
    }
  });

  for (final check in [1, 2, 3]) {
    final expected = check == 1
        ? PieceCreation.skipped
        : PieceCreation.uncertain;

    test('grant lookup failure at check $check stays local', () async {
      final dir = _Collection();
      dir.onCheck = (count) {
        if (count == check) throw Exception('private collection URL');
      };
      dir.result.complete(201);
      final op = DavPieceCreate(dir);
      expect(await op.create(_descriptor, _piece()), expected);
      expect(await op.create(_descriptor, _piece()), PieceCreation.skipped);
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
        expect(await op.create(_descriptor, _piece()), expected);
        expect(dir.writes, check == 3 ? 1 : 0);
      }
    });
  }

  test('revocation while queued prevents the PUT', () async {
    final dir = _Collection();
    final gate = dir.release = Completer<void>();
    final pending = DavPieceCreate(dir).create(_descriptor, _piece());
    await dir.entered.future;
    expect(dir.writes, 0);
    dir.granted = false;
    gate.complete();
    dir.result.complete(201);
    expect(await pending, PieceCreation.uncertain);
    expect(dir.writes, 0);
    dir.granted = true;
    expect(dir.lastCheck(), isFalse);
  });

  test('cancel while queued blocks a late handoff', () async {
    final dir = _Collection();
    final gate = dir.release = Completer<void>();
    final op = DavPieceCreate(dir);
    final pending = op.create(_descriptor, _piece());
    await dir.entered.future;
    op.cancel();
    expect(await pending, PieceCreation.uncertain);
    gate.complete();
    dir.result.complete(201);
    await Future<void>.delayed(Duration.zero);
    expect(dir.writes, 0);
    expect(dir.lastCheck(), isFalse);
  });

  testWidgets('expiry blocks a queued PUT', (tester) async {
    final dir = _Collection()..now = 89990;
    final gate = dir.release = Completer<void>();
    final pending = DavPieceCreate(dir).create(_descriptor, _piece());
    await tester.pump();
    expect(dir.entered.isCompleted, isTrue);
    var stopped = false;
    dir.stop.then((_) => stopped = true);
    await tester.pump(const Duration(milliseconds: 9));
    expect(stopped, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(stopped, isTrue);
    expect(await pending, PieceCreation.uncertain);
    gate.complete();
    dir.result.complete(201);
    await tester.pump();
    expect(dir.writes, 0);
    expect(dir.lastCheck(), isFalse);
  });

  test('cancel before dispatch prevents a write', () async {
    final dir = _Collection();
    final op = DavPieceCreate(dir);
    final pending = op.create(_descriptor, _piece());
    op.cancel();
    expect(await pending, PieceCreation.skipped);
    expect(dir.writes, 0);
  });

  test('cancel releases a stalled PUT and absorbs late errors', () async {
    final dir = _Collection();
    final op = DavPieceCreate(dir);
    final pending = op.create(_descriptor, _piece());
    await dir.entered.future;
    op.cancel();
    op.cancel();
    await dir.stop;
    expect(await pending, PieceCreation.uncertain);
    dir.result.completeError(Exception('late failure'));
    dir.granted = false;
    final restart = DavPieceCreate(dir);
    expect(await restart.create(_descriptor, _piece()), PieceCreation.skipped);
    expect(dir.writes, 1);
  });

  test('lost response or revoked grant leaves outcome uncertain', () async {
    for (final revoke in [true, false]) {
      final dir = _Collection();
      final pending = DavPieceCreate(dir).create(_descriptor, _piece());
      await dir.entered.future;
      if (revoke) {
        dir.granted = false;
        dir.result.complete(201);
      } else {
        dir.result.completeError(Exception('lost response'));
      }
      expect(await pending, PieceCreation.uncertain);
    }
  });

  test('an unapproved 201 cannot certify success', () async {
    final dir = _Collection()..bypass = true;
    dir.result.complete(201);
    expect(
      await DavPieceCreate(dir).create(_descriptor, _piece()),
      PieceCreation.uncertain,
    );
    expect(dir.lastCheck(), isFalse);
  });
  test(
    'authorization expires after preparation and cannot be replayed',
    () async {
      final dir = _Collection()..stage = true;
      final pending = DavPieceCreate(dir).create(_descriptor, _piece());
      await dir.entered.future;
      dir.now = 90000;
      expect(dir.lastCheck(), isFalse);
      dir.now = 0;
      expect(dir.lastCheck(), isFalse);
      dir.result.complete(201);
      expect(await pending, PieceCreation.uncertain);
      expect(dir.writes, 0);
    },
  );

  testWidgets('a stalled operation retires at its deadline', (tester) async {
    final port = _Collection()..stage = true;
    final operation = DavPieceCreate(port);
    final pending = operation.create(_descriptor, _piece());
    var finished = false;
    pending.then((_) => finished = true);
    await tester.pump();
    expect(finished, isFalse);
    await tester.pump(const Duration(seconds: 60));
    expect(finished, isTrue);
    expect(await pending, PieceCreation.uncertain);
    expect(port.lastCheck(), isFalse);
    port.result.complete(201);
    await tester.pump();
    expect(
      await operation.create(_descriptor, _piece()),
      PieceCreation.skipped,
    );
  });
}

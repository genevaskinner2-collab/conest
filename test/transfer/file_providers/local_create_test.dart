import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/local_create.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

final _key = 'ab' * 32;
final _digest = sha256.convert([1, 2, 3]).toString();
Uint8List _piece() => Uint8List.fromList([1, 2, 3]);

class _Writer implements OwnedPieceWriter {
  final started = Completer<void>();
  final result = Completer<bool>();
  late Future<void> stop;
  bool granted = true;
  int checks = 0;
  // A directory can be replaced under the same name without changing
  // account permissions or the offered piece.
  final selected = <String>[];
  late List<String> destination = selected;
  int get publishes => selected.length;
  Completer<void>? stage;
  bool bypass = false;
  late bool Function() lastCheck;
  bool unavailable = false;

  @override
  bool allows(String binding, int length, String digest) {
    checks++;
    if (unavailable) throw Exception('private directory');
    return granted &&
        identical(destination, selected) &&
        binding == _key &&
        length == 3 &&
        digest == _digest;
  }

  @override
  Future<bool> createExclusive(
    String binding,
    Uint8List sealed,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    expect(granted, isTrue);
    expect(checks, 1);
    expect(binding, _key);
    expect(sealed, _piece());
    expect(() => sealed[0] = 9, throwsUnsupportedError);
    expect(started.isCompleted, isFalse);
    stop = cancelled;
    lastCheck = authorize;
    started.complete();
    if (stage != null) await stage!.future;
    if (bypass) return true;
    if (!authorize()) throw Exception('publication denied');
    destination.add(binding);
    return result.future;
  }
}

void main() {
  test('rejects aliases and invalid sizes before consulting storage', () async {
    final writer = _Writer();
    for (final key in ['../x', 'a/b', _key.toUpperCase(), '$_key\n']) {
      final op = LocalPieceCreate(writer);
      expect(await op.create(key, _piece()), LocalCreation.skipped);
    }
    for (final size in [0, 4 * 1024 * 1024 + 1]) {
      final op = LocalPieceCreate(writer);
      expect(await op.create(_key, Uint8List(size)), LocalCreation.skipped);
    }
    expect(writer.checks, 0);
  });

  test('only an exact authorized descriptor can reach creation', () async {
    final writer = _Writer();
    final wrong = _piece()..[0] = 0;
    final a = LocalPieceCreate(writer);
    final b = LocalPieceCreate(writer);
    expect(await a.create(_key, wrong), LocalCreation.skipped);
    expect(await b.create('cd' * 32, _piece()), LocalCreation.skipped);
    writer.unavailable = true;
    final c = LocalPieceCreate(writer);
    expect(await c.create(_key, _piece()), LocalCreation.skipped);
    expect(writer.started.isCompleted, isFalse);
  });

  test('snapshots input and allows only one attempt', () async {
    final writer = _Writer();
    final op = LocalPieceCreate(writer);
    final input = _piece();
    final pending = op.create(_key, input);
    input[0] = 9;
    expect(await op.create(_key, input), LocalCreation.skipped);
    writer.result.complete(true);
    expect(await pending, LocalCreation.created);
    expect(writer.selected, [_key]);
    expect(writer.checks, 3);
  });

  test('replacement before staging skips storage', () async {
    final writer = _Writer()..destination = [];
    final op = LocalPieceCreate(writer);
    expect(await op.create(_key, _piece()), LocalCreation.skipped);
    expect(writer.started.isCompleted, isFalse);
    expect(writer.selected, isEmpty);
    expect(writer.destination, isEmpty);
  });

  test('replacement during staging denies publication', () async {
    final writer = _Writer();
    final gate = writer.stage = Completer<void>();
    final pending = LocalPieceCreate(writer).create(_key, _piece());
    await writer.started.future;

    final replacement = <String>['unrelated'];
    writer.destination = replacement;
    writer.result.complete(true);
    gate.complete();

    expect(await pending, LocalCreation.uncertain);
    expect(writer.checks, 2);
    expect(writer.selected, isEmpty);
    expect(replacement, ['unrelated']);
    writer.destination = writer.selected;
    expect(writer.lastCheck(), isFalse);
  });

  test('restart with a fresh grant reports a collision honestly', () async {
    final first = _Writer()..result.complete(true);
    final initial = LocalPieceCreate(first);
    expect(await initial.create(_key, _piece()), LocalCreation.created);
    final denied = _Writer()..granted = false;
    final restored = LocalPieceCreate(denied);
    expect(await restored.create(_key, _piece()), LocalCreation.skipped);
    expect(denied.started.isCompleted, isFalse);
    final writer = _Writer()..result.complete(false);
    final op = LocalPieceCreate(writer);
    expect(await op.create(_key, _piece()), LocalCreation.conflict);
    expect(await op.create(_key, _piece()), LocalCreation.skipped);
    expect(writer.checks, 3);
  });

  test('cancellation during hashing skips storage', () async {
    final writer = _Writer();
    final op = LocalPieceCreate(writer);
    final pending = op.create(_key, _piece());
    op.cancel();
    expect(await pending, LocalCreation.skipped);
    expect(writer.checks, 0);
  });

  for (final change in ['revoke', 'cancel', 'unavailable']) {
    test('staged write refuses $change before publication', () async {
      final writer = _Writer();
      final gate = writer.stage = Completer<void>();
      final op = LocalPieceCreate(writer);
      final pending = op.create(_key, _piece());
      await writer.started.future;
      switch (change) {
        case 'revoke':
          writer.granted = false;
        case 'cancel':
          op.cancel();
        case 'unavailable':
          writer.unavailable = true;
      }
      gate.complete();
      expect(await pending, LocalCreation.uncertain);
      writer.granted = true;
      writer.unavailable = false;
      expect(writer.lastCheck(), isFalse);
      expect(writer.publishes, 0);
    });
  }

  test('a writer cannot certify creation without approval', () async {
    final writer = _Writer()..bypass = true;
    final op = LocalPieceCreate(writer);
    expect(await op.create(_key, _piece()), LocalCreation.uncertain);
    expect(writer.lastCheck(), isFalse);
    expect(writer.publishes, 0);
  });

  test('publication approval cannot be reused while awaiting sync', () async {
    final writer = _Writer();
    final pending = LocalPieceCreate(writer).create(_key, _piece());
    await writer.started.future;
    expect(writer.publishes, 1);
    expect(writer.lastCheck(), isFalse);
    writer.result.complete(true);
    expect(await pending, LocalCreation.created);
  });

  test('cancellation during publish cannot certify a late success', () async {
    final writer = _Writer();
    final op = LocalPieceCreate(writer);
    final pending = op.create(_key, _piece());
    await writer.started.future;
    op.cancel();
    await writer.stop;
    expect(await pending, LocalCreation.uncertain);
    writer.result.complete(true);
  });

  test('loss of authority prevents reporting success', () async {
    final writer = _Writer();
    final pending = LocalPieceCreate(writer).create(_key, _piece());
    await writer.started.future;
    writer.granted = false;
    writer.result.complete(true);
    expect(await pending, LocalCreation.uncertain);
  });

  test('storage failure after dispatch is uncertain', () async {
    final writer = _Writer();
    final pending = LocalPieceCreate(writer).create(_key, _piece());
    await writer.started.future;
    writer.result.completeError(Exception('private path'));
    expect(await pending, LocalCreation.uncertain);
  });
}

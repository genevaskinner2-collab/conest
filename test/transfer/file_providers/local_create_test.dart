import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/owned_piece.dart';
import 'package:conest/src/transfer/file_providers/local_create.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

ProviderDescriptor _offer({
  String recipient = 'peer',
  int length = 3,
  String? digest,
}) => ProviderDescriptor(
  providerId: 'local',
  transferId: 'transfer',
  objectId: 'piece',
  recipientId: recipient,
  length: length,
  digest: digest ?? _digest,
  expiresAtMs: 90000,
);
final _descriptor = _offer();
final _key = _descriptor.binding;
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
  int nowMs() => now;
  int now = 0;

  @override
  bool allows(ProviderDescriptor descriptor) {
    final binding = descriptor.binding;
    final length = descriptor.length;
    final digest = descriptor.digest;
    checks++;
    if (unavailable) throw Exception('private directory');
    return granted &&
        identical(destination, selected) &&
        binding == _key &&
        length == 3 &&
        digest == _digest &&
        descriptor.expiresAtMs == _descriptor.expiresAtMs;
  }

  @override
  Future<bool> createExclusive(
    String binding,
    Uint8List sealed,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    if (!granted) throw StateError('not granted');
    if (checks != 1) throw StateError('unexpected checks');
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
    if (started.isCompleted) throw StateError('already started');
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
    for (final alias in ['../x', 'a/b', 'bad\n', 'https://x']) {
      expect(() => _offer(recipient: alias), throwsFormatException);
    }
    for (final length in [0, -1, 4194305]) {
      expect(() => _offer(length: length), throwsFormatException);
    }
    expect(() => _offer(digest: ''), throwsFormatException);
    expect(writer.checks, 0);
  });

  test('only an exact authorized descriptor can reach creation', () async {
    final writer = _Writer();
    final wrong = _piece()..[0] = 0;
    final a = LocalPieceCreate(writer);
    final b = LocalPieceCreate(writer);
    expect(await a.create(_descriptor, wrong), PieceCreation.skipped);
    expect(
      await b.create(_offer(recipient: 'other'), _piece()),
      PieceCreation.skipped,
    );
    writer.unavailable = true;
    final c = LocalPieceCreate(writer);
    expect(await c.create(_descriptor, _piece()), PieceCreation.skipped);
    expect(writer.started.isCompleted, isFalse);
  });

  test('snapshots input and allows only one attempt', () async {
    final writer = _Writer();
    final op = LocalPieceCreate(writer);
    final input = _piece();
    final pending = op.create(_descriptor, input);
    input[0] = 9;
    expect(await op.create(_descriptor, input), PieceCreation.skipped);
    writer.result.complete(true);
    expect(await pending, PieceCreation.created);
    expect(writer.checks, 3);
  });

  test('replacement before staging skips storage', () async {
    final writer = _Writer()..destination = ['unrelated'];
    final op = LocalPieceCreate(writer);
    expect(await op.create(_descriptor, _piece()), PieceCreation.skipped);
    expect(writer.started.isCompleted, isFalse);
    expect(writer.selected, isEmpty);
    expect(writer.destination, ['unrelated']);
  });

  test('replacement during staging denies publication', () async {
    final writer = _Writer();
    final gate = writer.stage = Completer<void>();
    final pending = LocalPieceCreate(writer).create(_descriptor, _piece());
    await writer.started.future;

    final replacement = <String>['unrelated'];
    writer.destination = replacement;
    writer.result.complete(true);
    gate.complete();

    expect(await pending, PieceCreation.uncertain);
    expect(writer.checks, 2);
    expect(writer.selected, isEmpty);
    expect(replacement, ['unrelated']);
    writer.destination = writer.selected;
    expect(writer.lastCheck(), isFalse);
  });

  test('restart with a fresh grant reports a collision honestly', () async {
    final first = _Writer()..result.complete(true);
    final initial = LocalPieceCreate(first);
    expect(await initial.create(_descriptor, _piece()), PieceCreation.created);
    final denied = _Writer()..granted = false;
    final restored = LocalPieceCreate(denied);
    expect(await restored.create(_descriptor, _piece()), PieceCreation.skipped);
    expect(denied.started.isCompleted, isFalse);
    final writer = _Writer()..result.complete(false);
    final op = LocalPieceCreate(writer);
    expect(await op.create(_descriptor, _piece()), PieceCreation.conflict);
    expect(await op.create(_descriptor, _piece()), PieceCreation.skipped);
    expect(writer.checks, 3);
  });

  test('cancellation during hashing skips storage', () async {
    final writer = _Writer();
    final op = LocalPieceCreate(writer);
    final pending = op.create(_descriptor, _piece());
    op.cancel();
    expect(await pending, PieceCreation.skipped);
    expect(writer.checks, 0);
  });

  for (final change in ['revoke', 'cancel', 'unavailable']) {
    test('staged write refuses $change before publication', () async {
      final writer = _Writer();
      final gate = writer.stage = Completer<void>();
      final op = LocalPieceCreate(writer);
      final pending = op.create(_descriptor, _piece());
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
      expect(await pending, PieceCreation.uncertain);
      writer.granted = true;
      writer.unavailable = false;
      expect(writer.lastCheck(), isFalse);
      expect(writer.publishes, 0);
    });
  }

  test('a writer cannot certify creation without approval', () async {
    final writer = _Writer()..bypass = true;
    final op = LocalPieceCreate(writer);
    expect(await op.create(_descriptor, _piece()), PieceCreation.uncertain);
    expect(writer.lastCheck(), isFalse);
    expect(writer.publishes, 0);
  });

  test('publication approval cannot be reused while awaiting sync', () async {
    final writer = _Writer();
    final pending = LocalPieceCreate(writer).create(_descriptor, _piece());
    await writer.started.future;
    expect(writer.publishes, 1);
    expect(writer.lastCheck(), isFalse);
    writer.result.complete(true);
    expect(await pending, PieceCreation.created);
  });

  test('cancellation during publish cannot certify a late success', () async {
    final writer = _Writer();
    final op = LocalPieceCreate(writer);
    final pending = op.create(_descriptor, _piece());
    await writer.started.future;
    op.cancel();
    await writer.stop;
    expect(await pending, PieceCreation.uncertain);
    writer.result.complete(true);
  });

  test('loss of authority prevents reporting success', () async {
    final writer = _Writer();
    final pending = LocalPieceCreate(writer).create(_descriptor, _piece());
    await writer.started.future;
    writer.granted = false;
    writer.result.complete(true);
    expect(await pending, PieceCreation.uncertain);
  });

  test('storage failure after dispatch is uncertain', () async {
    final writer = _Writer();
    final pending = LocalPieceCreate(writer).create(_descriptor, _piece());
    await writer.started.future;
    writer.result.completeError(Exception('private path'));
    expect(await pending, PieceCreation.uncertain);
  });

  testWidgets('a stalled operation retires at its deadline', (tester) async {
    final port = _Writer()..stage = Completer<void>();
    final operation = LocalPieceCreate(port);
    final pending = operation.create(_descriptor, _piece());
    var finished = false;
    pending.then((_) => finished = true);
    await tester.pump();
    expect(finished, isFalse);
    await tester.pump(const Duration(seconds: 60));
    expect(finished, isTrue);
    expect(await pending, PieceCreation.uncertain);
    expect(port.lastCheck(), isFalse);
    port.stage!.complete();
    await tester.pump();
    expect(
      await operation.create(_descriptor, _piece()),
      PieceCreation.skipped,
    );
  });
}

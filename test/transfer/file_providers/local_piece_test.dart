import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/local_piece.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

ProviderDescriptor _offer({
  String recipient = 'peer',
  int length = 3,
  int expiry = 90000,
  String? digest,
}) => ProviderDescriptor(
  providerId: 'local',
  transferId: 'transfer',
  objectId: 'piece',
  recipientId: recipient,
  length: length,
  digest: digest ?? _digest,
  expiresAtMs: expiry,
);
final _descriptor = _offer();
final _key = _descriptor.binding;
final _digest = sha256.convert([1, 2, 3]).toString();

class _Directory implements OwnedPieceDirectory {
  bool granted = true;
  void Function(int)? onCheck;
  int checks = 0;
  int reads = 0;
  final result = Completer<Uint8List?>();
  late Future<void> stop;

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
    return granted && binding == _key && length == 3 && digest == _digest;
  }

  @override
  Future<Uint8List?> readExact(
    String binding,
    int length,
    Future<void> cancelled,
  ) {
    if (binding != _key) throw StateError('wrong binding');
    expect(length, 3);
    if (!granted) throw StateError('not granted');
    if (++reads != 1) throw StateError('unexpected retry');
    stop = cancelled;
    return result.future;
  }
}

Future<Uint8List?> _read(LocalPieceRead reader) => reader.fetch(_descriptor);

void main() {
  test('rejects paths, aliases and bad sizes before lookup', () async {
    final dir = _Directory();
    for (final alias in ['../x', 'a/b', 'bad\n', 'https://x']) {
      expect(() => _offer(recipient: alias), throwsFormatException);
    }
    for (final length in [0, -1, 4194305]) {
      expect(() => _offer(length: length), throwsFormatException);
    }
    expect(() => _offer(digest: ''), throwsFormatException);
    expect(dir.checks, 0);
    expect(dir.reads, 0);
  });

  test('a valid key alone cannot authorize a read', () async {
    final dir = _Directory();
    final r = LocalPieceRead(dir);
    final data = await r.fetch(_offer(recipient: 'other'));
    expect(data, isNull);
    expect(dir.reads, 0);
  });

  test('a different length or digest cannot reuse the same grant', () async {
    final dir = _Directory();
    for (final (length, digest) in [(2, _digest), (3, 'cd' * 32)]) {
      final reader = LocalPieceRead(dir);
      final data = await reader.fetch(_offer(length: length, digest: digest));
      expect(data, isNull);
    }
    expect(dir.checks, 2);
    expect(dir.reads, 0);
  });

  test('cancellation inside initial approval prevents storage I/O', () async {
    final dir = _Directory();
    final reader = LocalPieceRead(dir);
    dir.onCheck = (_) => reader.cancel();
    expect(await _read(reader), isNull);
    expect(dir.reads, 0);
  });

  test('final approval cannot release bytes after cancellation', () async {
    final dir = _Directory();
    final reader = LocalPieceRead(dir);
    dir.onCheck = (count) {
      if (count == 2) reader.cancel();
    };
    final bytes = Uint8List.fromList([1, 2, 3]);
    dir.result.complete(bytes);
    expect(await _read(reader), isNull);
    expect(dir.checks, 2);
    expect(await _read(reader), isNull);
    expect(dir.reads, 1);

    final fresh = _Directory();
    fresh.result.complete(bytes);
    expect(await _read(LocalPieceRead(fresh)), [1, 2, 3]);
  });

  test('returns an independent verified copy only once', () async {
    final dir = _Directory();
    final source = Uint8List.fromList([1, 2, 3]);
    dir.result.complete(source);
    final reader = LocalPieceRead(dir);
    final data = await _read(reader);
    source[0] = 9;
    expect(data, [1, 2, 3]);
    expect(await _read(reader), isNull);
    expect(dir.checks, 2);
  });

  test('rejects missing, short, oversized and corrupt pieces', () async {
    for (final bytes in [
      null,
      [1],
      [1, 2, 3, 4],
      [3, 2, 1],
    ]) {
      final dir = _Directory();
      dir.result.complete(bytes == null ? null : Uint8List.fromList(bytes));
      expect(await _read(LocalPieceRead(dir)), isNull);
    }
  });

  test('revocation during a read discards verified bytes', () async {
    final dir = _Directory();
    final pending = _read(LocalPieceRead(dir));
    dir.granted = false;
    dir.result.complete(Uint8List.fromList([1, 2, 3]));
    expect(await pending, isNull);
    expect(dir.checks, 2);
  });

  test('cancel unblocks a read and absorbs late errors', () async {
    final dir = _Directory();
    final reader = LocalPieceRead(dir);
    final pending = _read(reader);
    expect(await _read(reader), isNull);
    reader.cancel();
    reader.cancel();
    await dir.stop;
    expect(await pending, isNull);
    dir.result.completeError(Exception('private path'));
    final restarted = _Directory()..granted = false;
    expect(await _read(LocalPieceRead(restarted)), isNull);
    expect(restarted.reads, 0);
  });

  test('a fresh grant permits restart after storage failure', () async {
    final dir = _Directory();
    final pending = _read(LocalPieceRead(dir));
    dir.result.completeError(Exception('private path'));
    expect(await pending, isNull);
    final fresh = _Directory();
    fresh.result.complete(Uint8List.fromList([1, 2, 3]));
    expect(await _read(LocalPieceRead(fresh)), [1, 2, 3]);
  });

  test('expiry denies late bytes and an expired restart before I/O', () async {
    final dir = _Directory();
    final pending = _read(LocalPieceRead(dir));
    dir.now = 90000;
    dir.result.complete(Uint8List.fromList([1, 2, 3]));
    expect(await pending, isNull);
    final fresh = _Directory()..now = 90000;
    expect(await _read(LocalPieceRead(fresh)), isNull);
    expect(fresh.reads, 0);
  });

  test('a different expiry cannot reuse the same grant', () async {
    final dir = _Directory();
    final reader = LocalPieceRead(dir);
    expect(await reader.fetch(_offer(expiry: 89999)), isNull);
    expect(dir.checks, 1);
    expect(dir.reads, 0);
  });

  testWidgets('a stalled read stops without cancellation', (tester) async {
    final dir = _Directory();
    final reader = LocalPieceRead(dir);
    final pending = _read(reader);
    var stopped = false;
    dir.stop.then((_) => stopped = true);
    await tester.pump(const Duration(seconds: 59));
    expect(stopped, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(stopped, isTrue);
    expect(await pending, isNull);
    dir.result.completeError(Exception('late failure'));
    await tester.pump();
    expect(await _read(reader), isNull);
  });

  testWidgets('earlier offer expiry stops a stalled read', (tester) async {
    final port = _Directory()..now = 89990;
    final operation = LocalPieceRead(port);
    final pending = operation.fetch(_descriptor);
    var finished = false;
    pending.then((_) => finished = true);
    await tester.pump(const Duration(milliseconds: 9));
    expect(finished, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(finished, isTrue);
    expect(await pending, isNull);
    port.result.complete(Uint8List.fromList([1, 2, 3]));
    await tester.pump();
    expect(await operation.fetch(_descriptor), isNull);
  });
}

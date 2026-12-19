import 'dart:typed_data';

import 'package:conest/src/transfer/file_providers/telegram_receive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _sender = 'alicebot';
const _bot = 42;

TelegramExpectedPiece _ref(
  Uint8List bytes, {
  String sender = _sender,
  String? binding,
  String? digest,
}) => (
  binding: binding ?? 'ab' * 32,
  recipientBot: _bot,
  sender: sender,
  length: bytes.length,
  digest: digest ?? sha256.convert(bytes).toString(),
);

bool _unexpected(TelegramExpectedPiece _) => fail('unexpected grant check');

void main() {
  test('matches the maximum piece once and snapshots its bytes', () {
    final frame = Uint8List(2820);
    final ref = _ref(frame);
    var calls = 0;
    final read = TelegramPieceReceive(ref, (value) {
      expect(value, ref);
      expect(++calls, 1);
      return true;
    });
    final result = read.accept(_bot, _sender, frame);
    frame[0] = 9;
    expect(result, Uint8List(2820));
    expect(read.accept(_bot, _sender, Uint8List(2820)), isNull);
  });

  test('rejects empty and oversized frames before authorization', () {
    for (final size in [0, 2821, 3072]) {
      final frame = Uint8List(size);
      final read = TelegramPieceReceive(_ref(frame), _unexpected);
      expect(read.accept(_bot, _sender, frame), isNull);
    }
  });

  test('invalid metadata cannot authorize a frame', () {
    final frame = Uint8List(1);
    for (final ref in [
      _ref(frame, sender: 'invalid'),
      _ref(frame, binding: ''),
      _ref(frame, binding: 'AB' * 32),
      _ref(frame, digest: 'bad'),
    ]) {
      final read = TelegramPieceReceive(ref, _unexpected);
      expect(read.accept(_bot, ref.sender, frame), isNull);
    }
  });

  test('unrelated frames cannot consume the expected piece', () {
    final frame = Uint8List.fromList([1, 2]);
    var calls = 0;
    final read = TelegramPieceReceive(_ref(frame), (_) => ++calls == 1);
    expect(read.accept(43, _sender, frame), isNull);
    expect(read.accept(_bot, 'otherbot', frame), isNull);
    expect(read.accept(_bot, _sender, Uint8List(1)), isNull);
    expect(read.accept(_bot, _sender, Uint8List(2)), isNull);
    expect(calls, 0);
    expect(read.accept(_bot, _sender, frame), frame);
  });

  test('a revoked attempt stays closed after signing back in', () {
    final frame = Uint8List(1);
    final ref = _ref(frame);
    var live = false;
    final old = TelegramPieceReceive(ref, (_) => live);
    expect(old.accept(_bot, _sender, frame), isNull);
    live = true;
    expect(old.accept(_bot, _sender, frame), isNull);
    final fresh = TelegramPieceReceive(ref, (_) => live);
    expect(fresh.accept(_bot, _sender, frame), frame);
  });

  test('cancellation discards a late frame', () {
    final frame = Uint8List(1);
    final read = TelegramPieceReceive(_ref(frame), _unexpected);
    read.cancel();
    read.cancel();
    expect(read.accept(_bot, _sender, frame), isNull);
  });

  test('cancellation during the grant check wins', () {
    final frame = Uint8List(1);
    late TelegramPieceReceive read;
    read = TelegramPieceReceive(_ref(frame), (_) {
      read.cancel();
      return true;
    });
    expect(read.accept(_bot, _sender, frame), isNull);
  });

  test('a reentrant grant check cannot deliver twice', () {
    final frame = Uint8List(1);
    late TelegramPieceReceive read;
    read = TelegramPieceReceive(_ref(frame), (_) {
      expect(read.accept(_bot, _sender, frame), isNull);
      return true;
    });
    expect(read.accept(_bot, _sender, frame), frame);
  });
}

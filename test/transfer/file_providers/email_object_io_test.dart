import 'dart:async';
import 'dart:typed_data';

import 'package:conest/src/email/carrier_mail.dart';
import 'package:conest/src/transfer/file_providers/email_object_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Mail implements ObjectSmtp, ObjectImap {
  final piece = Uint8List.fromList([1, 2]);
  Uint8List? message = Uint8List.fromList([7, 8, 9]);
  Uint8List? decoded = Uint8List.fromList([1, 2]);
  final encoding = Completer<void>();
  int expectedLength = 2;
  final calls = <String>[];
  Future<void>? stop;
  void Function()? onSubmit;
  final queued = Completer<void>();
  Completer<void>? release;
  bool Function()? lastCheck;
  Completer<void>? delayDecode;

  @override
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled) async {
    calls.add('encode');
    stop = cancelled;
    if (!encoding.isCompleted) encoding.complete();
    await Future<void>.value();
    expect(sealed, [1, 2]);
    return message!;
  }

  @override
  Future<void> submit(
    Uint8List bytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    lastCheck = authorize;
    queued.complete();
    await release?.future;
    if (!authorize()) return;
    calls.add('submit');
    onSubmit?.call();
    expect(cancelled, same(stop));
    expect(bytes, message);
    expect(bytes, isNot(same(message)));
  }

  @override
  Future<Uint8List?> peek(int maxBytes, Future<void> cancelled) async {
    calls.add('peek');
    stop = cancelled;
    expect(maxBytes, maxCarrierMailBytes);
    return message;
  }

  @override
  Future<Uint8List?> decode(
    Uint8List bytes,
    int maxBytes,
    Future<void> cancelled,
  ) async {
    calls.add('decode');
    expect(cancelled, same(stop));
    expect(bytes, message);
    expect(bytes, isNot(same(message)));
    expect(maxBytes, expectedLength);
    await delayDecode?.future;
    return decoded;
  }
}

void main() {
  final digest = sha256.convert([1, 2]).toString();
  late _Mail mail;
  late EmailObjectIo io;
  late bool allowed;

  setUp(() {
    mail = _Mail();
    allowed = true;
    io = EmailObjectIo(2, digest, () => allowed);
  });

  test('invalid lengths and denied access never touch a port', () async {
    for (final length in [0, -1, maxCarrierMailBytes + 1]) {
      final attempt = EmailObjectIo(length, digest, () => true);
      expect(await attempt.fetch(mail), isNull);
    }
    expect(await io.send(mail, Uint8List(1)), MailSubmission.skipped);
    allowed = false;
    expect(await EmailObjectIo(2, digest, () => allowed).fetch(mail), isNull);
    expect(mail.calls, isEmpty);
  });

  test('malformed digests never reach either port', () async {
    for (final value in ['', digest.toUpperCase(), '${digest}0']) {
      final sender = EmailObjectIo(2, value, () => true);
      expect(await sender.send(mail, mail.piece), MailSubmission.skipped);
      expect(await EmailObjectIo(2, value, () => true).fetch(mail), isNull);
    }
    expect(mail.calls, isEmpty);
  });

  test('same-length substitution cannot be sent or delivered', () async {
    final other = Uint8List.fromList([2, 1]);
    expect(await io.send(mail, other), MailSubmission.skipped);
    expect(mail.calls, isEmpty);
    mail.decoded = other;
    expect(await EmailObjectIo(2, digest, () => true).fetch(mail), isNull);
    expect(mail.calls, ['peek', 'decode']);
  });

  test('large decoded pieces are checked against the signed digest', () async {
    const size = 65537;
    final bytes = Uint8List(size);
    final hash = sha256.convert(bytes).toString();
    mail.expectedLength = size;
    mail.decoded = bytes;
    final copy = await EmailObjectIo(size, hash, () => true).fetch(mail);
    bytes.last = 1;
    expect(copy?.last, 0);
    expect(await EmailObjectIo(size, hash, () => true).fetch(mail), isNull);
  });

  test('revocation while verifying stops encoding', () async {
    final pending = io.send(mail, mail.piece);
    allowed = false;
    expect(await pending, MailSubmission.skipped);
    expect(mail.calls, isEmpty);
  });

  test('snapshots input and submits once even with concurrent calls', () async {
    final pending = io.send(mail, mail.piece);
    mail.piece[0] = 4;
    expect(await io.send(mail, mail.piece), MailSubmission.skipped);
    expect(await pending, MailSubmission.accepted);
    expect(mail.calls, ['encode', 'submit']);
  });

  test('SMTP checks the complete encoded message size', () async {
    for (final size in [0, maxCarrierMailBytes + 1, maxCarrierMailBytes]) {
      mail.message = Uint8List(size);
      final attempt = EmailObjectIo(2, digest, () => true);
      final result = await attempt.send(mail, mail.piece);
      expect(
        result,
        size == maxCarrierMailBytes
            ? MailSubmission.accepted
            : MailSubmission.skipped,
      );
    }
    expect(mail.calls, ['encode', 'encode', 'encode', 'submit']);
  });

  test('cancellation during encoding prevents submission', () async {
    final pending = io.send(mail, mail.piece);
    await mail.encoding.future;
    io.cancel();
    await mail.stop;
    expect(await pending, MailSubmission.skipped);
    expect(mail.calls, ['encode']);
  });

  for (final change in ['cancel', 'revoke']) {
    test('queued SMTP refuses $change at dispatch', () async {
      final gate = mail.release = Completer<void>();
      final result = io.send(mail, mail.piece);
      await mail.queued.future;
      if (change == 'cancel') {
        io.cancel();
      } else {
        allowed = false;
      }
      gate.complete();
      expect(await result, MailSubmission.skipped);
      allowed = true;
      expect(mail.lastCheck!(), isFalse);
      expect(mail.calls, ['encode']);
    });
  }

  test('failed queue cannot reuse its authorization', () async {
    final gate = mail.release = Completer<void>();
    final result = io.send(mail, mail.piece);
    await mail.queued.future;
    gate.completeError(TimeoutException('queue'));
    await expectLater(result, throwsA(isA<TimeoutException>()));
    expect(mail.lastCheck!(), isFalse);
    expect(mail.calls, ['encode']);
  });

  test('permission lookup failure after dispatch is uncertain', () async {
    var offline = false;
    final attempt = EmailObjectIo(2, digest, () {
      if (offline) throw TimeoutException('permission lookup');
      return true;
    });
    mail.onSubmit = () => offline = true;
    expect(await attempt.send(mail, mail.piece), MailSubmission.uncertain);
    offline = false;
    expect(await attempt.send(mail, mail.piece), MailSubmission.skipped);
    expect(mail.lastCheck!(), isFalse);
    expect(mail.calls, ['encode', 'submit']);
  });

  test('failed dispatch check never submits a message', () async {
    final gate = mail.release = Completer<void>();
    final attempt = EmailObjectIo(2, digest, () {
      if (!allowed) throw TimeoutException('permission lookup');
      return true;
    });
    final result = attempt.send(mail, mail.piece);
    await mail.queued.future;
    allowed = false;
    gate.complete();
    await expectLater(result, throwsA(isA<TimeoutException>()));
    allowed = true;
    expect(mail.lastCheck!(), isFalse);
    expect(mail.calls, ['encode']);
  });

  test('lost SMTP acknowledgement leaves delivery uncertain', () async {
    mail.onSubmit = () {
      expect(mail.lastCheck!(), isFalse);
      throw TimeoutException('ack');
    };
    expect(await io.send(mail, mail.piece), MailSubmission.uncertain);
    expect(await io.send(mail, mail.piece), MailSubmission.skipped);
    expect(mail.calls, ['encode', 'submit']);
  });

  for (final copy in ['valid', 'missing', 'untrusted', 'changed']) {
    test('restart after lost reply is read-only with $copy mail', () async {
      mail.onSubmit = () => throw TimeoutException('lost reply');
      expect(await io.send(mail, mail.piece), MailSubmission.uncertain);
      expect(mail.calls, ['encode', 'submit']);

      final restored = _Mail();
      if (copy == 'missing') restored.message = null;
      if (copy == 'untrusted') restored.decoded = null;
      if (copy == 'changed') restored.decoded = Uint8List.fromList([2, 1]);
      final recovery = EmailObjectIo.recoverUncertain(2, digest, () => allowed);
      Future<MailSubmission> retry() => recovery.send(restored, restored.piece);

      expect(await retry(), MailSubmission.skipped);
      expect(restored.calls, isEmpty);
      final result = await recovery.fetch(restored);
      expect(result, copy == 'valid' ? mail.piece : isNull);
      expect(await retry(), MailSubmission.skipped);
      expect(await recovery.fetch(restored), isNull);
      expect(restored.calls, ['peek', if (copy != 'missing') 'decode']);
    });
  }

  test('revocation while recovering discards the decoded copy', () async {
    final recovery = EmailObjectIo.recoverUncertain(2, digest, () => allowed);
    final gate = mail.delayDecode = Completer<void>();
    final pending = recovery.fetch(mail);
    await Future<void>.delayed(Duration.zero);
    expect(mail.calls, ['peek', 'decode']);
    allowed = false;
    gate.complete();
    expect(await pending, isNull);
    allowed = true;
    expect(await recovery.send(mail, mail.piece), MailSubmission.skipped);
    expect(mail.calls, ['peek', 'decode']);
  });

  test('cancellation during submission leaves delivery uncertain', () async {
    mail.onSubmit = io.cancel;
    expect(await io.send(mail, mail.piece), MailSubmission.uncertain);
    expect(await io.send(mail, mail.piece), MailSubmission.skipped);
    expect(mail.calls, ['encode', 'submit']);
  });

  test('missing, empty and oversized mail never reaches decode', () async {
    for (final size in [null, 0, maxCarrierMailBytes + 1]) {
      mail.message = size == null ? null : Uint8List(size);
      expect(await EmailObjectIo(2, digest, () => true).fetch(mail), isNull);
    }
    expect(mail.calls, ['peek', 'peek', 'peek']);
  });

  test('authorization lost during peek prevents decoding', () async {
    final pending = io.fetch(mail);
    allowed = false;
    expect(await pending, isNull);
    expect(mail.calls, ['peek']);
  });

  test('rejects failed authentication and wrong decoded lengths', () async {
    for (final size in [null, 1, 3]) {
      mail.decoded = size == null ? null : Uint8List(size);
      expect(await EmailObjectIo(2, digest, () => true).fetch(mail), isNull);
    }
    expect(mail.calls, ['peek', 'decode', 'peek', 'decode', 'peek', 'decode']);
  });

  test('late decode is discarded and restart reads a fresh copy', () async {
    final gate = mail.delayDecode = Completer<void>();
    final pending = io.fetch(mail);
    await Future<void>.delayed(Duration.zero);
    expect(mail.calls, ['peek', 'decode']);
    io.cancel();
    gate.complete();
    expect(await pending, isNull);
    expect(await io.fetch(mail), isNull);
    final copy = await EmailObjectIo(2, digest, () => allowed).fetch(mail);
    mail.decoded![0] = 5;
    expect(copy, [1, 2]);
    expect(mail.calls, ['peek', 'decode', 'peek', 'decode']);
  });
}

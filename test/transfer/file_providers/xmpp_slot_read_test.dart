import 'dart:async';
import 'dart:io';

import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/xmpp_slot_read.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

final _slot = Uri.parse('https://files.example.org/get/part?ticket=test');

class _Response extends Fake implements HttpClientResponse {
  @override
  int statusCode = 200;
  @override
  int contentLength = -1;
  Stream<List<int>> body = Stream.fromIterable([
    [1, 2],
    [3],
  ]);
  bool read = false;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    read = true;
    return body.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

class _Request extends Fake implements HttpClientRequest {
  final response = _Response();
  void Function()? onConfigure;
  bool _followRedirects = true;

  @override
  bool get followRedirects => _followRedirects;

  @override
  set followRedirects(bool value) {
    _followRedirects = value;
    onConfigure?.call();
  }

  Completer<void>? wait;
  bool sent = false;

  @override
  Future<HttpClientResponse> close() async {
    sent = true;
    if (followRedirects) throw StateError('redirects enabled');
    if (wait != null) await wait!.future;
    return response;
  }
}

class _Client extends Fake implements HttpClient {
  final request = _Request();
  Completer<void>? wait;
  int opens = 0;
  bool closed = false;
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    if (url != _slot) throw StateError('wrong slot');
    if (autoUncompress) throw StateError('compression enabled');
    if (++opens != 1) throw StateError('unexpected retry');
    if (wait != null) await wait!.future;
    return request;
  }

  @override
  void close({bool force = false}) {
    if (!force) throw StateError('expected forced close');
    if (closed) throw StateError('duplicate close');
    closed = true;
  }
}

void main() {
  late _Client client;
  late _Response response;
  late XmppSlotRead reader;
  final digest = sha256.convert([1, 2, 3]).toString();

  late bool granted;
  late int now;
  int clock() => now;
  ProviderDescriptor piece(
    int length,
    String hash, {
    String recipient = 'peer',
    String transfer = 'transfer',
    String? membership,
    int expiry = 60000,
  }) => ProviderDescriptor(
    providerId: 'xmpp',
    transferId: transfer,
    groupId: membership == null ? null : 'group',
    membershipId: membership,
    objectId: 'piece',
    recipientId: recipient,
    length: length,
    digest: hash,
    expiresAtMs: expiry,
  );
  final expectedPiece = piece(3, digest);

  bool allows(Uri slot, ProviderDescriptor descriptor) =>
      granted && slot == _slot && descriptor.binding == expectedPiece.binding;

  setUp(() {
    now = 0;
    granted = true;
    client = _Client();
    response = client.request.response;
    reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
  });

  Future<List<int>?> read() =>
      reader.fetch(_slot, descriptor: expectedPiece, advertisedLimit: 3);

  test('rejects invalid slots and limits before allocating a client', () async {
    Future<List<int>?> invalid(Uri uri, int length, int limit) {
      final attempt = XmppSlotRead(
        () => fail('unexpected connection'),
        nowMs: clock,
        allows: (_, _) => fail('unexpected authorization'),
      );
      return attempt.fetch(
        uri,
        descriptor: piece(length, digest),
        advertisedLimit: limit,
      );
    }

    for (final url in ['http://host/x', 'https://a@host/x', '/x', '#x']) {
      expect(await invalid(Uri.parse(url), 3, 3), isNull);
    }
    expect(await invalid(_slot, 3, 2), isNull);
    expect(() => piece(0, digest), throwsFormatException);
    expect(() => piece(4194305, digest), throwsFormatException);
  });

  test('a different origin, ticket, size or digest cannot connect', () async {
    Future<void> denied(Uri url, int size, String hash) async {
      final attempt = XmppSlotRead(
        () => fail('unexpected connection'),
        nowMs: clock,
        allows: allows,
      );
      final result = await attempt.fetch(
        url,
        descriptor: piece(size, hash),
        advertisedLimit: 4,
      );
      expect(result, isNull);
    }

    await denied(_slot.replace(host: 'other.example.org'), 3, digest);
    await denied(_slot.replace(query: 'ticket=other'), 3, digest);
    await denied(_slot, 4, digest);
    await denied(_slot, 3, 'a' * 64);
  });

  test('revocation during client creation prevents connection', () async {
    reader = XmppSlotRead(
      () {
        granted = false;
        return client;
      },
      nowMs: clock,
      allows: allows,
    );
    expect(await read(), isNull);
    expect(client.opens, 0);
    expect(client.closed, isTrue);
  });

  test('revocation during request setup prevents dispatch', () async {
    client.request.onConfigure = () => granted = false;
    expect(await read(), isNull);
    expect(client.opens, 1);
    expect(client.request.sent, isFalse);
    expect(client.closed, isTrue);
  });

  test('revocation during streaming stops at the next chunk', () async {
    var drained = false;
    response.body = (() async* {
      yield [1];
      granted = false;
      yield [2];
      drained = true;
      yield [3];
    })();
    expect(await read(), isNull);
    expect(drained, isFalse);
    expect(client.closed, isTrue);
  });

  test('revocation while opening stops dispatch', () async {
    final pending = read();
    granted = false;
    expect(await pending, isNull);
    expect(client.opens, 1);
    expect(client.request.sent, isFalse);
    expect(client.closed, isTrue);
  });

  test('revocation at end of body also denies a fresh reader', () async {
    response.body = (() async* {
      yield [1, 2, 3];
      granted = false;
    })();
    expect(await read(), isNull);
    expect(client.closed, isTrue);
    client = _Client();
    reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
    expect(await read(), isNull);
    expect(client.opens, 0);
  });

  test('reads the exact GET URL once and verifies chunked bytes', () async {
    expect(await read(), [1, 2, 3]);
    expect(await read(), isNull);
    expect(client.closed, isTrue);
  });

  test('rejects redirects before reading any body', () async {
    response.statusCode = 307;
    expect(await read(), isNull);
    expect(response.read, isFalse);
    expect(client.closed, isTrue);
  });

  test('rejects a conflicting declared size before reading', () async {
    response.contentLength = 4;
    expect(await read(), isNull);
    expect(response.read, isFalse);
    expect(client.closed, isTrue);
  });

  for (final bytes in [
    [1, 2],
    [1, 2, 3, 4],
    [3, 2, 1],
  ]) {
    test('rejects invalid body $bytes', () async {
      response.body = Stream.value(bytes);
      expect(await read(), isNull);
      expect(client.closed, isTrue);
    });
  }

  test('cancellation closes the client and suppresses late bytes', () async {
    response.body = (() async* {
      yield [1];
      reader.cancel();
      yield [2, 3];
    })();
    expect(await read(), isNull);
    expect(client.closed, isTrue);
    expect(await read(), isNull);
  });

  test('restart after a broken stream fetches the complete object', () async {
    response.body = (() async* {
      yield [1];
      throw const HttpException('interrupted');
    })();
    expect(await read(), isNull);
    expect(client.closed, isTrue);
    client = _Client();
    reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
    expect(await read(), [1, 2, 3]);
  });

  test('large objects verify off the calling isolate', () async {
    final bytes = List.filled(65537, 7);
    response.body = Stream.value(bytes);
    final expected = sha256.convert(bytes).toString();
    reader = XmppSlotRead(
      () => client,
      nowMs: clock,
      allows: (url, descriptor) =>
          url == _slot &&
          descriptor.length == bytes.length &&
          descriptor.digest == expected,
    );
    final result = await reader.fetch(
      _slot,
      descriptor: piece(bytes.length, expected),
      advertisedLimit: bytes.length,
    );
    expect(result, bytes);
    expect(client.closed, isTrue);
  });

  test('a different recipient cannot reuse a GET capability', () async {
    expect(
      await reader.fetch(
        _slot,
        descriptor: piece(3, digest, recipient: 'other'),
        advertisedLimit: 3,
      ),
      isNull,
    );
    expect(client.opens, 0);
  });

  test('expiry after opening refuses dispatch', () async {
    final pending = read();
    now = 60000;
    expect(await pending, isNull);
    expect(client.request.sent, isFalse);
  });

  test('the same bytes and slot cannot substitute a group offer', () async {
    final offer = piece(3, digest, membership: 'current');
    bool approved(Uri slot, ProviderDescriptor candidate) =>
        slot == _slot && candidate.binding == offer.binding;
    for (final other in [
      expectedPiece,
      piece(3, digest, membership: 'previous'),
      piece(3, digest, membership: 'current', transfer: 'other'),
      piece(3, digest, membership: 'current', expiry: 60001),
    ]) {
      final attempt = XmppSlotRead(
        () => fail('unexpected connection'),
        nowMs: clock,
        allows: approved,
      );
      expect(
        await attempt.fetch(_slot, descriptor: other, advertisedLimit: 3),
        isNull,
      );
    }
    final fresh = XmppSlotRead(() => client, nowMs: clock, allows: approved);
    expect(await fresh.fetch(_slot, descriptor: offer, advertisedLimit: 3), [
      1,
      2,
      3,
    ]);
  });

  test('an expired offer cannot open a connection', () async {
    now = expectedPiece.expiresAtMs;
    expect(await read(), isNull);
    expect(client.opens, 0);
  });

  test('expiry during request setup prevents dispatch', () async {
    client.request.onConfigure = () => now = 60000;
    expect(await read(), isNull);
    expect(client.request.sent, isFalse);
    expect(client.closed, isTrue);
  });

  for (final seconds in [20, 6]) {
    testWidgets('trickle stops at ${seconds}s', (tester) async {
      now = seconds == 6 ? 54000 : 0;
      reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
      final stream = StreamController<List<int>>();
      response.body = stream.stream;
      final pending = read();
      var done = false;
      pending.then((_) => done = true);
      await tester.pump();
      expect(response.read, isTrue);
      await tester.pump(Duration(seconds: seconds ~/ 2));
      stream.add([1]);
      await tester.pump(Duration(seconds: seconds ~/ 2 - 1));
      stream.add([2]);
      await tester.pump();
      expect(done, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(done, isTrue);
      expect(client.closed, isTrue);
      expect(await pending, isNull);
      stream.add([3]);
      await tester.pump();
      unawaited(stream.close());
      await tester.pump();
      expect(await read(), isNull);
    });
  }

  for (final stage in ['open', 'headers', 'body']) {
    testWidgets('deadline retires a stalled $stage and rejects late work', (
      tester,
    ) async {
      final gate = Completer<void>();
      reader = XmppSlotRead(() => client, nowMs: clock, allows: allows);
      switch (stage) {
        case 'open':
          client.wait = gate;
        case 'headers':
          client.request.wait = gate;
        case 'body':
          response.body = (() async* {
            yield [1];
            await gate.future;
            yield [2, 3];
          })();
      }
      final pending = read();
      var done = false;
      pending.then((_) => done = true);
      await tester.pump();
      expect(client.closed, isFalse);
      await tester.pump(const Duration(seconds: 20));
      expect(done, isTrue);
      expect(await pending, isNull);
      expect(client.closed, isTrue);
      gate.complete();
      await tester.pump();
      if (stage == 'open') expect(client.request.sent, isFalse);
      if (stage == 'headers') expect(response.read, isFalse);
      expect(await read(), isNull);
    });
  }
}

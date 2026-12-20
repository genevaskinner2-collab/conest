import 'dart:async';
import 'dart:io';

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
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>>)? onTimeout,
  }) {
    read = true;
    return body.timeout(timeLimit, onTimeout: onTimeout);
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

  bool sent = false;

  @override
  Future<HttpClientResponse> close() async {
    sent = true;
    expect(followRedirects, isFalse);
    return response;
  }
}

class _Client extends Fake implements HttpClient {
  final request = _Request();
  int opens = 0;
  bool closed = false;
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    expect(url, _slot);
    expect(autoUncompress, isFalse);
    expect(++opens, 1);
    return request;
  }

  @override
  void close({bool force = false}) {
    expect(force, isTrue);
    expect(closed, isFalse);
    closed = true;
  }
}

void main() {
  late _Client client;
  late _Response response;
  late XmppSlotRead reader;
  final digest = sha256.convert([1, 2, 3]).toString();

  late bool granted;

  bool allows(Uri slot, int length, String hash) =>
      granted && slot == _slot && length == 3 && hash == digest;

  setUp(() {
    granted = true;
    client = _Client();
    response = client.request.response;
    reader = XmppSlotRead(() => client, allows: allows);
  });

  Future<List<int>?> read() =>
      reader.fetch(_slot, length: 3, advertisedLimit: 3, digest: digest);

  test('rejects invalid slots and limits before allocating a client', () async {
    Future<List<int>?> invalid(Uri uri, int length, int limit) {
      final attempt = XmppSlotRead(
        () => fail('unexpected connection'),
        allows: (_, _, _) => fail('unexpected authorization'),
      );
      return attempt.fetch(
        uri,
        length: length,
        advertisedLimit: limit,
        digest: digest,
      );
    }

    for (final url in ['http://host/x', 'https://a@host/x', '/x', '#x']) {
      expect(await invalid(Uri.parse(url), 3, 3), isNull);
    }
    expect(await invalid(_slot, 3, 2), isNull);
    expect(await invalid(_slot, 0, 3), isNull);
    expect(await invalid(_slot, 4194305, 5000000), isNull);
  });

  test('a different origin, ticket, size or digest cannot connect', () async {
    Future<void> denied(Uri url, int size, String hash) async {
      final attempt = XmppSlotRead(
        () => fail('unexpected connection'),
        allows: allows,
      );
      final result = await attempt.fetch(
        url,
        length: size,
        advertisedLimit: 4,
        digest: hash,
      );
      expect(result, isNull);
    }

    await denied(_slot.replace(host: 'other.example.org'), 3, digest);
    await denied(_slot.replace(query: 'ticket=other'), 3, digest);
    await denied(_slot, 4, digest);
    await denied(_slot, 3, 'a' * 64);
  });

  test('revocation during client creation prevents connection', () async {
    reader = XmppSlotRead(() {
      granted = false;
      return client;
    }, allows: allows);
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
    reader = XmppSlotRead(() => client, allows: allows);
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
    reader = XmppSlotRead(() => client, allows: allows);
    expect(await read(), [1, 2, 3]);
  });

  test('large objects verify off the calling isolate', () async {
    final bytes = List.filled(65537, 7);
    response.body = Stream.value(bytes);
    final expected = sha256.convert(bytes).toString();
    reader = XmppSlotRead(
      () => client,
      allows: (url, size, hash) =>
          url == _slot && size == bytes.length && hash == expected,
    );
    final result = await reader.fetch(
      _slot,
      length: bytes.length,
      advertisedLimit: bytes.length,
      digest: expected,
    );
    expect(result, bytes);
    expect(client.closed, isTrue);
  });
}

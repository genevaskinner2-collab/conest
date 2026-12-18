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
  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async {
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

  setUp(() {
    client = _Client();
    response = client.request.response;
    reader = XmppSlotRead(() => client);
  });

  Future<List<int>?> read() =>
      reader.fetch(_slot, length: 3, advertisedLimit: 3, digest: digest);

  test('rejects invalid slots and limits before allocating a client', () async {
    Future<List<int>?> invalid(Uri uri, int length, int limit) {
      final attempt = XmppSlotRead(() => fail('unexpected connection'));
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
    reader = XmppSlotRead(() => client);
    expect(await read(), [1, 2, 3]);
  });

  test('large objects verify off the calling isolate', () async {
    final bytes = List.filled(65537, 7);
    response.body = Stream.value(bytes);
    final result = await reader.fetch(
      _slot,
      length: bytes.length,
      advertisedLimit: bytes.length,
      digest: sha256.convert(bytes).toString(),
    );
    expect(result, bytes);
    expect(client.closed, isTrue);
  });
}

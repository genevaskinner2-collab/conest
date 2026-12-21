import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conest/src/discord/discord_api.dart';
import 'package:conest/src/transfer/file_providers/discord_read.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _sender = '111111111111111111';
const _recipient = '222222222222222222';
const _channel = '333333333333333333';
const _message = '444444444444444444';

DiscordPieceRef _ref(
  int size, {
  String sender = _sender,
  String recipient = _recipient,
  String channel = _channel,
  String message = _message,
}) => (
  sender: sender,
  recipient: recipient,
  channel: channel,
  message: message,
  length: size,
  digest: sha256.convert(Uint8List(size)).toString(),
);

Map<String, Object> _post(int size) => {
  'id': _message,
  'channel_id': _channel,
  'author': {'id': _sender, 'bot': true},
  'content': '<@$_recipient> ${base64.encode(Uint8List(size))}',
};

class _Api implements DiscordApi {
  final response = Completer<Object?>();
  int calls = 0;
  int closes = 0;

  @override
  Future<Object?> call(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Duration timeout = const Duration(seconds: 30),
  }) {
    expect(++calls, 1);
    expect(closes, 0);
    expect(method, 'GET');
    expect(path, '/channels/$_channel/messages/$_message');
    expect(query, isNull);
    expect(body, isNull);
    return response.future;
  }

  @override
  void close() => expect(++closes, 1);
}

Future<Uint8List?> _fetch(Map<String, Object> post, int size) async {
  final api = _Api();
  api.response.complete(post);
  final read = DiscordPieceRead(() => api, (_) => true);
  final result = await read.fetch(_ref(size));
  expect(api.closes, 1);
  return result;
}

void main() {
  test('accepts the largest complete frame for this mention', () async {
    expect(await _fetch(_post(1482), 1482), Uint8List(1482));
  });

  test('invalid references or denied access never open an API', () async {
    for (final ref in [_ref(0), _ref(1483), _ref(1, message: '../x')]) {
      final read = DiscordPieceRead(() => fail('opened'), (_) => true);
      expect(await read.fetch(ref), isNull);
    }
    final denied = DiscordPieceRead(() => fail('opened'), (_) => false);
    expect(await denied.fetch(_ref(1)), isNull);
  });

  for (final id in ['0$_sender', '18446744073709551616']) {
    for (final entry in {
      'sender': _ref(1, sender: id),
      'recipient': _ref(1, recipient: id),
      'channel': _ref(1, channel: id),
      'message': _ref(1, message: id),
    }.entries) {
      test('rejects ${entry.key} $id before authorization', () async {
        final read = DiscordPieceRead(
          () => fail('opened'),
          (_) => fail('requested authorization'),
        );
        expect(await read.fetch(entry.value), isNull);
      });
    }
  }

  test('accepts the largest unsigned 64-bit sender ID', () async {
    const sender = '18446744073709551615';
    final api = _Api();
    api.response.complete({
      ..._post(1),
      'author': {'id': sender, 'bot': true},
    });
    final read = DiscordPieceRead(() => api, (_) => true);
    expect(await read.fetch(_ref(1, sender: sender)), [0]);
    expect(api.closes, 1);
  });

  test('revocation during open prevents GET and denied restart', () async {
    final api = _Api();
    api.response.complete(_post(1));
    var live = true;
    final ref = _ref(1);
    final read = DiscordPieceRead(() {
      live = false;
      return api;
    }, (candidate) => live && candidate == ref);

    expect(await read.fetch(ref), isNull);
    expect(api.calls, 0);
    expect(api.closes, 1);
    final retry = DiscordPieceRead(() => fail('reopened'), (_) => live);
    expect(await retry.fetch(ref), isNull);
  });

  test('cancellation inside the dispatch check prevents GET', () async {
    final api = _Api();
    api.response.complete(_post(1));
    var opened = false;
    late final DiscordPieceRead read;
    read = DiscordPieceRead(
      () {
        opened = true;
        return api;
      },
      (_) {
        if (opened) read.cancel();
        return true;
      },
    );

    expect(await read.fetch(_ref(1)), isNull);
    expect(api.calls, 0);
    expect(api.closes, 1);
  });

  test('rejects substitutions and webhook messages', () async {
    for (final change in [
      {'id': _channel},
      {'channel_id': _message},
      {'webhook_id': _sender},
      {
        'author': {'id': _sender, 'bot': false},
      },
      {
        'author': {'id': _recipient, 'bot': true},
      },
      {'content': '<@$_sender> AA=='},
    ]) {
      expect(await _fetch({..._post(1), ...change}, 1), isNull);
    }
  });

  test('rejects invalid, noncanonical and corrupt payloads', () async {
    for (final data in ['!!!!', 'AB==', 'AQ==', 'AAAA', 'AA== ']) {
      final post = _post(1)..['content'] = '<@$_recipient> $data';
      expect(await _fetch(post, 1), isNull);
    }
  });

  test('revocation while awaiting the message discards bytes', () async {
    final api = _Api();
    var live = true;
    final read = DiscordPieceRead(() => api, (_) => live);
    final pending = read.fetch(_ref(1));
    live = false;
    api.response.complete(_post(1));
    expect(await pending, isNull);
    expect(api.closes, 1);
  });

  test('cancel closes a stalled GET and restart uses a fresh API', () async {
    final api = _Api();
    final read = DiscordPieceRead(() => api, (_) => true);
    final pending = read.fetch(_ref(1));
    expect(await read.fetch(_ref(1)), isNull);
    read.cancel();
    read.cancel();
    expect(await pending, isNull);
    expect(api.closes, 1);
    api.response.completeError(const DiscordException('/', 0, 'closed'));
    expect(await _fetch(_post(1), 1), [0]);
  });

  test('preserves rate limits for the scheduler without retry', () async {
    final api = _Api();
    final read = DiscordPieceRead(() => api, (_) => true);
    final pending = read.fetch(_ref(1));
    const error = DiscordException('/', 429, 'slow', retryAfter: 2);
    api.response.completeError(error);
    await expectLater(pending, throwsA(same(error)));
    expect(api.closes, 1);
  });
}

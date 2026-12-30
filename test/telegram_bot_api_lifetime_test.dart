import 'dart:async';
import 'dart:io';

import 'package:conest/src/telegram/telegram_bot_api.dart';
import 'package:flutter_test/flutter_test.dart';

const _token = '100001:fixture_fixture_fixture_fixture';

class _DelayedClient extends Fake implements HttpClient {
  final ready = Completer<HttpClientRequest>();

  @override
  Future<HttpClientRequest> postUrl(Uri url) => ready.future;

  @override
  void close({bool force = false}) {}
}

class _LateRequest extends Fake implements HttpClientRequest {
  bool aborted = false;
  bool used = false;

  @override
  Future<HttpClientResponse> get done => Completer<HttpClientResponse>().future;

  @override
  set followRedirects(bool value) => used = true;

  @override
  void abort([Object? exception, StackTrace? stackTrace]) => aborted = true;
}

void main() {
  test(
    'M30 a timed-out bot send cannot start writing when the socket arrives',
    () async {
      final client = _DelayedClient();
      final api = HttpTelegramBotApi(_token, client: client);
      addTearDown(api.close);
      final request = _LateRequest();
      await expectLater(
        api.call('sendMessage', {'text': 'frame'}, Duration.zero),
        throwsA(
          isA<TelegramBotException>().having(
            (e) => e.description,
            'reason',
            'timed out',
          ),
        ),
      );
      client.ready.complete(request);
      await Future<void>.delayed(Duration.zero);
      expect(request.used, isFalse);
      expect(request.aborted, isTrue);
    },
  );

  test(
    'M30 a socket error cannot copy a bot token into setup feedback',
    () async {
      final client = _DelayedClient();
      final api = HttpTelegramBotApi(_token, client: client);
      addTearDown(api.close);
      final response = api.call('getMe');
      client.ready.completeError(
        const SocketException('Could not open /bot$_token/getMe'),
      );
      await expectLater(
        response,
        throwsA(
          isA<TelegramBotException>().having(
            (e) => e.description,
            'reason',
            isNot(contains(_token)),
          ),
        ),
      );
    },
  );

  test('M30 bot names use the entire 5–32 character range', () {
    for (final total in [4, 5, 6, 7, 31, 32, 33, 34]) {
      expect(
        isValidTelegramBotUsername('${'a' * (total - 3)}bot'),
        total >= 5 && total <= 32,
        reason: 'length $total',
      );
    }
  });
}

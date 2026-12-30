import 'dart:convert';
import 'dart:io';

import 'package:conest/src/matrix_oauth.dart';
import 'package:flutter_test/flutter_test.dart';

Future<(int, String)> _get(Uri url) async {
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(url)).close();
    return (response.statusCode, await utf8.decoder.bind(response).join());
  } finally {
    client.close();
  }
}

void main() {
  test('the browser redirect completes the callback once', () async {
    final loopback = await MatrixOAuthLoopback.bind();
    addTearDown(loopback.close);
    loopback.expectStateOf(Uri.parse('https://account.x/authorize?state=s1'));
    expect(loopback.redirectUri.host, '127.0.0.1');
    expect(loopback.redirectUri.path, '/callback');

    final stray = await _get(
      loopback.redirectUri.replace(path: '/favicon.ico'),
    );
    expect(stray.$1, 404);
    final empty = await _get(loopback.redirectUri);
    expect(empty.$1, 404);
    // A forged redirect without the sign-in's state is ignored.
    final forged = await _get(
      loopback.redirectUri.replace(
        queryParameters: {'error': 'access_denied', 'state': 'other'},
      ),
    );
    expect(forged.$1, 404);

    final redirect = loopback.redirectUri.replace(
      queryParameters: {'code': 'abc', 'state': 's1'},
    );
    final page = await _get(redirect);
    expect(page.$1, 200);
    expect(page.$2, contains('Redirect received'));
    expect(page.$2, isNot(contains('Signed in')));
    final callback = await loopback.callback;
    expect(callback.queryParameters, {'code': 'abc', 'state': 's1'});
    expect(
      callback.replace(query: '').toString(),
      startsWith('http://127.0.0.1:'),
    );

    // Only the first redirect counts.
    final again = await _get(redirect);
    expect(again.$1, 404);
  });

  test('an error redirect is handed on for the SDK to report', () async {
    final loopback = await MatrixOAuthLoopback.bind();
    addTearDown(loopback.close);
    loopback.expectStateOf(Uri.parse('https://account.x/authorize?state=s'));
    final page = await _get(
      loopback.redirectUri.replace(
        queryParameters: {'error': 'access_denied', 'state': 's'},
      ),
    );
    expect(page.$2, contains('not completed'));
    expect((await loopback.callback).queryParameters['error'], 'access_denied');
  });

  test('malformed redirects leave the browser sign-in pending', () async {
    final loopback = await MatrixOAuthLoopback.bind();
    addTearDown(loopback.close);
    loopback.expectStateOf(Uri.parse('https://account.x/authorize?state=s'));
    for (final query in [
      'state=s&code=',
      'state=s&error=',
      'state=s&code=a&error=access_denied',
      'state=s&code=a&code=b',
      'state=s&error=a&error=b',
      'state=s&state=s&code=a',
    ]) {
      final page = await _get(loopback.redirectUri.replace(query: query));
      expect(page.$1, 404, reason: query);
    }
    final valid = loopback.redirectUri.replace(query: 'state=s&code=a%2Bb&x=1');
    expect((await _get(valid)).$1, 200);
    expect(await loopback.callback, valid);
  });

  test('only one concurrent browser redirect is acknowledged', () async {
    final loopback = await MatrixOAuthLoopback.bind();
    addTearDown(loopback.close);
    loopback.expectStateOf(Uri.parse('https://account.x/authorize?state=s'));
    final urls = [
      for (final code in ['a', 'b'])
        loopback.redirectUri.replace(query: 'state=s&code=$code'),
    ];
    final pages = await Future.wait(urls.map(_get));
    expect(pages.map((page) => page.$1), unorderedEquals([200, 404]));
    final winner = pages.indexWhere((page) => page.$1 == 200);
    expect(await loopback.callback, urls[winner]);
  });

  test('cancelling fails the wait', () async {
    final loopback = await MatrixOAuthLoopback.bind();
    addTearDown(loopback.close);
    loopback.expectStateOf(Uri.parse('https://account.x/authorize?state=s'));
    loopback.cancel();
    await expectLater(loopback.callback, throwsStateError);
    final lateUrl = loopback.redirectUri.replace(query: 'state=s&code=a');
    expect((await _get(lateUrl)).$1, 404);
  });
}

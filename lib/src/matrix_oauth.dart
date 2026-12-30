import 'dart:async';
import 'dart:io';

/// Receives the browser's redirect at the end of a Matrix browser sign-in
/// (OAuth 2.0 for native apps, RFC 8252): a one-shot HTTP listener on the
/// loopback interface, on every platform.
class MatrixOAuthLoopback {
  MatrixOAuthLoopback._(this._server) {
    _server.listen(_handle, onError: (Object _) {});
    // A cancel may land before anyone waits on the callback.
    _callback.future.ignore();
  }

  /// Listens on a free loopback port.
  static Future<MatrixOAuthLoopback> bind() async => MatrixOAuthLoopback._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
  );

  static const _path = '/callback';

  final HttpServer _server;
  final _callback = Completer<Uri>();
  String? _state;
  bool _claimed = false;

  static String? _single(List<String>? values) {
    if (values == null || values.length != 1 || values.single.isEmpty) {
      return null;
    }
    return values.single;
  }

  /// Only a redirect carrying the `state` of [authorizationUrl] counts, so
  /// another local process or a web page probing ports cannot end the
  /// sign-in with a forged error.
  void expectStateOf(Uri authorizationUrl) =>
      _state = _single(authorizationUrl.queryParametersAll['state']);

  Uri get redirectUri => Uri.parse('http://127.0.0.1:${_server.port}$_path');

  /// The full redirect URL the browser was sent to, carrying either the
  /// authorization code or an error, and the state to check.
  Future<Uri> get callback => _callback.future;

  void cancel([Object? reason]) {
    if (_callback.isCompleted) return;
    _callback.completeError(
      reason ?? StateError('The browser sign-in was cancelled.'),
    );
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final query = request.uri.queryParametersAll;
    final response = request.response;
    final error = query.containsKey('error');
    final isCallback =
        request.method == 'GET' &&
        request.uri.path == _path &&
        _state != null &&
        _single(query['state']) == _state &&
        error != query.containsKey('code') &&
        _single(query[error ? 'error' : 'code']) != null;
    if (!isCallback || _claimed || _callback.isCompleted) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    // Reserve the one redirect before flushing the page. A duplicate must
    // not win the race, and cancellation can still retire this attempt.
    final redirect = redirectUri.replace(query: request.uri.query);
    _claimed = true;
    final heading = error ? 'Sign-in was not completed' : 'Redirect received';
    try {
      response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.html
        ..write(
          '<!doctype html><meta charset="utf-8"><title>Conest</title>'
          '<body style="font-family:sans-serif;text-align:center;padding:3em">'
          '<h2>$heading</h2>'
          '<p>You can close this tab and return to Conest.</p></body>',
        );
      await response.close();
    } on IOException {
      // Closing the tab does not invalidate a redirect already received.
    } finally {
      if (!_callback.isCompleted) _callback.complete(redirect);
    }
  }
}

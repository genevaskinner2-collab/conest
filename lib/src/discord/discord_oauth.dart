import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'discord_directory.dart';

typedef DiscordBrowser = Future<void> Function(Uri url);

/// Expected failures have no user-supplied response, callback URL or token.
enum DiscordSignInError {
  cancelled,
  denied,
  unavailable,
  invalid,
  expired,
  rateLimited,
  offline,
  timeout,
}

bool validDiscordApplicationId(String value) =>
    RegExp(r'^[1-9][0-9]{14,19}$').hasMatch(value) &&
    BigInt.parse(value).bitLength <= 64;

/// One authorization attempt. Discord requires an exact registered redirect.
/// Only authorization codes are accepted. No implicit grant or secret input.
final class DiscordAuthorization {
  DiscordAuthorization(this.applicationId, {this.includeConnections = false}) {
    if (!validDiscordApplicationId(applicationId)) {
      throw DiscordSignInError.invalid;
    }
  }

  static final callback = Uri.parse('http://127.0.0.1:53217/conest/discord');
  final bool includeConnections;
  Set<String> get _scopes => {
    'identify',
    'guilds',
    'guilds.members.read',
    if (includeConnections) 'connections',
  };
  final String applicationId;
  final _state = _nonce();
  final _verifier = _nonce();
  bool _completed = false;

  static String _nonce() {
    final random = Random.secure();
    return base64Url
        .encode(List.generate(32, (_) => random.nextInt(256)))
        .replaceAll('=', '');
  }

  Uri get url => Uri.https('discord.com', '/oauth2/authorize', {
    'client_id': applicationId,
    'response_type': 'code',
    'prompt': 'consent',
    'scope': _scopes.join(' '),
    'redirect_uri': callback.toString(),
    'state': _state,
    'code_challenge': base64Url
        .encode(sha256.convert(ascii.encode(_verifier)).bytes)
        .replaceAll('=', ''),
    'code_challenge_method': 'S256',
  });

  // Invalid requests must neither complete nor cancel an unrelated sign-in.
  String? receive(Uri uri) {
    if (_completed ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        uri.scheme != callback.scheme ||
        !uri.hasAuthority ||
        uri.origin != callback.origin ||
        uri.path != callback.path ||
        uri.query.length > 4096) {
      return null;
    }
    final params = uri.queryParametersAll;
    if (params.values.any((values) => values.length != 1) ||
        params['state']?.single != _state ||
        params['iss']?.single != 'https://discord.com') {
      return null;
    }
    final code = params['code']?.single;
    if (params.containsKey('error')) {
      if (code != null) return null;
      _completed = true;
      throw DiscordSignInError.denied;
    }
    if (code == null || code.isEmpty || code.length > 2048) return null;
    _completed = true;
    return code;
  }
}

/// Operations for the signed-in person. No arbitrary routes, Gateway,
/// message APIs or credentials from the legacy Discord store.
abstract interface class DiscordConnection {
  factory DiscordConnection() = _OAuthConnection;
  Future<DiscordDirectory> authorize(
    String applicationId,
    DiscordBrowser open, {
    required bool includeConnections,
  });
  Future<List<DiscordLinkedAccount>> connections(String userId);
  Future<DiscordDirectory> refresh(String userId);
  Future<DiscordMembership> membership(String userId, String guildId);
  void close();
}

final class _OAuthConnection implements DiscordConnection {
  final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..userAgent = 'Conest (https://github.com/glitch-228/conest, OAuth2)';
  bool _closed = false;
  HttpServer? _listener;
  Completer<String>? _waiting;
  String? _application;
  Set<String> _requested = const {};
  String? _access;
  String? _refresh;
  DateTime? _expires;
  DateTime? _retry;
  DiscordDirectory? _directory;

  void _check() {
    if (_closed) throw DiscordSignInError.cancelled;
    if (_retry?.isAfter(DateTime.now()) == true) {
      throw DiscordSignInError.rateLimited;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _access = null;
    _refresh = null;
    _directory = null;
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) {
      waiting.completeError(DiscordSignInError.cancelled);
    }
    _client.close(force: true);
    final server = _listener;
    _listener = null;
    if (server != null) unawaited(server.close(force: true));
  }

  @override
  Future<DiscordDirectory> authorize(
    String applicationId,
    DiscordBrowser open, {
    required bool includeConnections,
  }) async {
    _check();
    if (_application != null) throw DiscordSignInError.invalid;
    final flow = DiscordAuthorization(
      applicationId,
      includeConnections: includeConnections,
    );
    _requested = flow._scopes;
    _application = applicationId;
    final code = await _browser(flow, open);
    _check();
    await _exchange({
      'grant_type': 'authorization_code',
      'code': code,
      'code_verifier': flow._verifier,
      'redirect_uri': DiscordAuthorization.callback.toString(),
    });
    return _load(null);
  }

  Future<String> _browser(
    DiscordAuthorization flow,
    DiscordBrowser open,
  ) async {
    final redirect = DiscordAuthorization.callback;
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      redirect.port,
    );
    if (_closed) {
      await server.close(force: true);
      throw DiscordSignInError.cancelled;
    }
    final done = Completer<String>();
    done.future.ignore();
    try {
      _check();
      _listener = server;
      _waiting = done;
      server.listen(
        (request) async {
          final response = request.response;
          try {
            String? code;
            var denied = false;
            if (!done.isCompleted &&
                request.method == 'GET' &&
                request.headers.host == redirect.host &&
                request.headers.port == redirect.port &&
                request.uri.path == redirect.path &&
                !request.uri.hasAuthority &&
                !request.uri.hasFragment &&
                request.uri.query.length <= 4096) {
              try {
                code = flow.receive(redirect.replace(query: request.uri.query));
              } on DiscordSignInError {
                denied = true;
              }
            }
            final accepted = code != null || denied;
            response.statusCode = accepted
                ? HttpStatus.ok
                : HttpStatus.notFound;
            response.headers
              ..contentType = ContentType.text
              ..set(HttpHeaders.cacheControlHeader, 'no-store')
              ..set('Referrer-Policy', 'no-referrer');
            if (accepted) {
              response.write('Return to Conest. You can close this tab.');
            }
            try {
              await response.close().timeout(const Duration(seconds: 3));
            } finally {
              if (!done.isCompleted) {
                if (denied) done.completeError(DiscordSignInError.denied);
                if (code != null) done.complete(code);
              }
            }
          } catch (_) {
            // A malformed local request or a closed browser cannot leak data.
            try {
              await response.close();
            } catch (_) {}
          }
        },
        onError: (Object _) {
          if (!done.isCompleted) {
            done.completeError(DiscordSignInError.unavailable);
          }
        },
      );
      await open(flow.url).timeout(const Duration(seconds: 15));
      return await done.future.timeout(const Duration(minutes: 3));
    } finally {
      _waiting = null;
      if (identical(server, _listener) || !_closed) {
        _listener = null;
        await server.close(force: true);
      }
    }
  }

  Future<void> _exchange(Map<String, String> form) async {
    final body = await _request(
      '/api/oauth2/token',
      form: {'client_id': _application!, ...form},
    );
    _check();
    if (body is! Map ||
        body['token_type']?.toString().toLowerCase() != 'bearer') {
      throw DiscordSignInError.invalid;
    }
    final scope = body['scope'];
    final token = body['access_token'];
    final refresh = body['refresh_token'];
    final duration = body['expires_in'];
    if (scope is! String ||
        !_sameScopes(scope) ||
        token is! String ||
        !_validToken(token) ||
        (refresh != null && (refresh is! String || !_validToken(refresh))) ||
        duration is! int ||
        duration <= 0 ||
        duration > 31536000) {
      throw DiscordSignInError.invalid;
    }
    _access = token;
    _refresh = refresh as String?;
    _expires = DateTime.now().add(Duration(seconds: duration));
  }

  static bool _validToken(String token) =>
      token.isNotEmpty &&
      token.length <= 4096 &&
      !token.contains(RegExp(r'[^!-~]'));

  bool _sameScopes(String scope) {
    final scopes = scope.trim().split(RegExp(r'\s+')).toSet();
    return scopes.length == _requested.length && scopes.containsAll(_requested);
  }

  Future<Object?> _ensureAccess(String userId) async {
    _check();
    if (userId != _directory?.userId) throw DiscordSignInError.invalid;
    if (_expires?.isAfter(DateTime.now().add(const Duration(seconds: 30))) ==
        true) {
      return null;
    }
    final refresh = _refresh;
    if (refresh == null) throw DiscordSignInError.expired;
    await _exchange({'grant_type': 'refresh_token', 'refresh_token': refresh});
    try {
      final user = await _request('/api/v10/users/@me');
      if (user is! Map || user['id'] != userId) {
        throw DiscordSignInError.invalid;
      }
      return user;
    } catch (_) {
      // The new grant is unusable until tied to the same person.
      close();
      throw DiscordSignInError.expired;
    }
  }

  @override
  Future<DiscordDirectory> refresh(String userId) async {
    final user = await _ensureAccess(userId);
    return _load(userId, refreshed: user);
  }

  Future<DiscordDirectory> _load(String? expected, {Object? refreshed}) async {
    final user = refreshed ?? await _request('/api/v10/users/@me');
    if (user is! Map || (expected != null && user['id'] != expected)) {
      throw DiscordSignInError.invalid;
    }
    final guilds = await _request(
      '/api/v10/users/@me/guilds',
      query: {'with_counts': 'true', 'limit': '200'},
    );
    _check();
    return _directory = DiscordDirectory.fromResponses(
      user,
      guilds,
      expected: expected,
    );
  }

  @override
  Future<List<DiscordLinkedAccount>> connections(String userId) async {
    if (!_requested.contains('connections')) throw DiscordSignInError.denied;
    await _ensureAccess(userId);
    final rows = await _request('/api/v10/users/@me/connections');
    _check();
    return DiscordLinkedAccount.fromResponse(rows, expected: userId);
  }

  @override
  Future<DiscordMembership> membership(String userId, String guildId) async {
    if (_directory?.guilds.any((g) => g.id == guildId) != true) {
      throw DiscordSignInError.invalid;
    }
    await _ensureAccess(userId);
    final member = await _request('/api/v10/users/@me/guilds/$guildId/member');
    _check();
    return DiscordMembership.fromResponse(
      member,
      expected: userId,
      guildId: guildId,
    );
  }

  Future<Object?> _request(
    String path, {
    Map<String, String>? form,
    Map<String, String>? query,
  }) async {
    _check();
    Future<Object?> send() async {
      final uri = Uri.https('discord.com', path, query);
      final request = await _client.openUrl(form == null ? 'GET' : 'POST', uri);
      _check();
      request.followRedirects = false;
      if (form != null) {
        request.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/x-www-form-urlencoded',
        );
        request.add(utf8.encode(Uri(queryParameters: form).query));
      } else {
        final token = _access;
        if (token == null) throw DiscordSignInError.expired;
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      final response = await request.close();
      _check();
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (bytes.length + chunk.length > 1024 * 1024) {
          throw DiscordSignInError.invalid;
        }
        bytes.add(chunk);
      }
      _check();
      if (response.statusCode == 429) {
        final retry = double.tryParse(
          response.headers.value('retry-after') ?? '',
        );
        final delay = retry != null && retry.isFinite
            ? retry.clamp(1, 86400).ceil()
            : 60;
        _retry = DateTime.now().add(Duration(seconds: delay));
        throw DiscordSignInError.rateLimited;
      }
      if (response.statusCode == 401 ||
          (form != null && response.statusCode == 400)) {
        throw DiscordSignInError.expired;
      }
      if (response.statusCode == 403) throw DiscordSignInError.denied;
      if (response.statusCode != 200) throw DiscordSignInError.unavailable;
      return jsonDecode(utf8.decode(bytes.takeBytes()));
    }

    try {
      return await send().timeout(const Duration(seconds: 25));
    } on TimeoutException {
      close();
      throw DiscordSignInError.timeout;
    }
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

import '../native_library.dart';
import 'discord_directory.dart';

part 'discord_http.dart';
part 'discord_posting.dart';
part 'discord_sessions.dart';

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
  storage,
  timeout,
  readTimeout,
  application,
  scope,
  browser,
  callback,
}

bool validDiscordApplicationId(String value) =>
    RegExp(r'^[1-9][0-9]{14,19}$').hasMatch(value) &&
    BigInt.parse(value).bitLength <= 64;

/// One authorization attempt. Discord requires an exact registered redirect.
/// Only authorization codes are accepted. No implicit grant or secret input.
final class DiscordAuthorization {
  DiscordAuthorization(this.applicationId, {this.includeConnections = false})
    : _channelPosting = false {
    if (!validDiscordApplicationId(applicationId)) {
      throw DiscordSignInError.invalid;
    }
  }

  DiscordAuthorization.forChannel(this.applicationId)
    : includeConnections = false,
      _channelPosting = true {
    if (!validDiscordApplicationId(applicationId)) {
      throw DiscordSignInError.invalid;
    }
    if (!DiscordDirectory.features.channelPosting) {
      throw DiscordSignInError.unavailable;
    }
  }

  static final callback = Uri.parse('http://127.0.0.1:53217/conest/discord');
  final bool includeConnections;
  final bool _channelPosting;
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

  late final Uri url = Uri.https('discord.com', '/oauth2/authorize', {
    ...DiscordBrowserPolicy.parameters(
      application: applicationId,
      state: _state,
      challenge: base64Url
          .encode(sha256.convert(ascii.encode(_verifier)).bytes)
          .replaceAll('=', ''),
      connections: includeConnections,
      channelPosting: _channelPosting,
    ),
    'redirect_uri': callback.toString(),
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
    final code = params['code']?.firstOrNull;
    final admission = DiscordBrowserPolicy.admit(
      issued: _state,
      state: params['state']?.firstOrNull ?? '',
      issuer: params['iss']?.firstOrNull ?? '',
      codeLength: code != null && code.contains(RegExp(r'[^!-~]'))
          ? 0
          : code?.length,
      error: params.containsKey('error'),
      duplicate: params.values.any((values) => values.length != 1),
      implicit: const [
        'access_token',
        'refresh_token',
        'id_token',
        'token_type',
        'expires_in',
      ].any(params.containsKey),
    );
    if (admission == DiscordAdmission.ignore) return null;
    _completed = true;
    if (admission == DiscordAdmission.denied) {
      final issue = DiscordBrowserPolicy.issue(
        params['error']?.single,
        exchange: false,
      );
      throw DiscordSignInError.values.byName(issue ?? 'denied');
    }
    return code;
  }
}

/// Operations for the signed-in person. No arbitrary routes, Gateway,
/// message APIs or credentials from the legacy Discord store.
abstract interface class DiscordConnection {
  factory DiscordConnection({bool Function()? allowed}) = _OAuthConnection;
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

abstract interface class DiscordAccessReader {
  Future<DiscordAccess> readAccess(String userId);
}

/// The delay already selected by the request planner. Never retries
/// anything itself, including when a parked account becomes current.
abstract interface class DiscordRetryInfo implements DiscordConnection {
  Duration? get retryIn;
}

/// A verified profile whose initial directory did not finish. Contains
/// only the information needed for a one-time user decision.
final class DiscordPendingLogin {
  DiscordPendingLogin(this.userId, this.username, this.window);
  final String userId;
  final String username;
  final Duration window;
}

abstract interface class DiscordLoginContinuation implements DiscordConnection {
  DiscordPendingLogin? get pending;
  Future<DiscordDirectory> complete(DiscordPendingLogin pending);
}

abstract interface class DiscordImageLifetime {
  Duration? remainingAccess(DiscordDirectory current);
}

abstract interface class DiscordInviteReader {
  Duration? inviteWindow(DiscordDirectory current);
  Future<DiscordServerInvite?> readInvite(
    DiscordDirectory current,
    DiscordInviteLink link,
  );
}

abstract interface class DiscordMembershipHistory {
  DiscordMembership? recentMembership(DiscordDirectory current, String guildId);
  void clearMemberships();
  DiscordMemberChecks? checkedMemberships(DiscordDirectory current);
}

final class _OAuthConnection
    implements
        DiscordPersistentConnection,
        DiscordAccessReader,
        DiscordInviteReader,
        DiscordImageLifetime,
        DiscordRetryInfo,
        DiscordLoginContinuation,
        DiscordChannelAccess,
        DiscordMembershipHistory {
  _OAuthConnection({bool Function()? allowed}) : _allowed = allowed;

  final bool Function()? _allowed;
  HttpClient? _client;
  _DiscordHttp? _http;
  bool _transportChosen = false;
  HttpClient _transport() => _client ??= (HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..userAgent = 'Conest (https://github.com/glitch-228/conest, OAuth2)');
  bool _closed = false;
  late final _ChannelGateway _posting = _ChannelGateway(this);
  @override
  DiscordChannelGateway? get posting =>
      !_closed && _http != null && DiscordDirectory.features.channelPosting
      ? _posting
      : null;
  HttpServer? _listener;
  Completer<String>? _waiting;
  String? _application;
  bool _requestedConnections = false;
  final _clock = Stopwatch()..start();
  DiscordGrant? _grant;
  String? _access;
  String? _refresh;
  Duration? _renewAt;
  Duration? _retryAt;
  Duration? _exchangeStarted;
  ({DiscordPendingLogin prompt, DiscordDirectory identity, Duration deadline})?
  _opening;
  bool _continued = false;

  @override
  DiscordPendingLogin? get pending =>
      _continued || _closed ? null : _opening?.prompt;

  @override
  Future<DiscordDirectory> complete(DiscordPendingLogin review) async {
    _check();
    if (!identical(review, pending) || _directory != null) {
      throw DiscordSignInError.cancelled;
    }
    _continued = true;
    return _load(DiscordRead.refresh, review.userId, continuation: review);
  }

  @override
  Duration? get retryIn {
    final until = _retryAt;
    if (_closed || until == null) return null;
    final remaining = until - _clock.elapsed;
    return remaining > Duration.zero ? remaining : null;
  }

  DiscordDirectory? _directory;
  DiscordMemberViews? _recent;

  @override
  void clearMemberships() => _recent = null;

  @override
  Duration? remainingAccess(DiscordDirectory current) {
    final renewal = _renewAt;
    if (_closed ||
        _allowed?.call() == false ||
        !identical(current, _directory) ||
        renewal == null) {
      return null;
    }
    final remaining = renewal - _clock.elapsed;
    return remaining <= Duration.zero ? null : remaining;
  }

  @override
  Duration? inviteWindow(DiscordDirectory current) => remainingAccess(current);

  @override
  Future<DiscordServerInvite?> readInvite(
    DiscordDirectory current,
    DiscordInviteLink link,
  ) async {
    _check();
    if (!DiscordDirectory.features.serverInvite ||
        inviteWindow(current) == null ||
        retryIn != null) {
      return null;
    }
    try {
      final response = await _request(
        'invite',
        invite: link,
        expected: current.userId,
      );
      _check();
      if (inviteWindow(current) == null) return null;
      return DiscordServerInvite.read(link, response, projected: _http != null);
    } on FormatException {
      return null;
    } on IOException {
      throw DiscordSignInError.unavailable;
    }
  }

  @override
  DiscordMemberChecks? checkedMemberships(DiscordDirectory current) {
    final remaining = remainingAccess(current);
    return remaining == null ? null : _recent?.checked(current, remaining);
  }

  @override
  DiscordMembership? recentMembership(
    DiscordDirectory current,
    String guildId,
  ) => remainingAccess(current) == null
      ? null
      : _recent?.lookup(current, guildId);

  void _check() {
    if (_closed) throw DiscordSignInError.cancelled;
    if (_opening case final paused? when _clock.elapsed >= paused.deadline) {
      close();
      throw DiscordSignInError.expired;
    }
    // The controller can already have changed mode or gone offline while
    // it is still committing the change and before stop() is called.
    if (_allowed?.call() == false) {
      close();
      throw DiscordSignInError.offline;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _posting.cancelChoice();
    _clock.stop();
    _access = null;
    _refresh = null;
    _grant = null;
    _directory = null;
    _opening = null;
    clearMemberships();
    onVerified = null;
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) {
      waiting.completeError(DiscordSignInError.cancelled);
    }
    _http?.close();
    _http = null;
    _client?.close(force: true);
    _client = null;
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
    if (!DiscordDirectory.available ||
        (includeConnections && !DiscordDirectory.features.connections)) {
      throw DiscordSignInError.unavailable;
    }
    final flow = DiscordAuthorization(
      applicationId,
      includeConnections: includeConnections,
    );
    _requestedConnections = includeConnections;
    _application = applicationId;
    final code = await _browser(flow, open);
    _check();
    return _load(
      DiscordRead.authorize,
      null,
      proof: {
        'code': code,
        'code_verifier': flow._verifier,
        'redirect_uri': DiscordAuthorization.callback.toString(),
      },
    );
  }

  @override
  Future<DiscordDirectory> resume(DiscordSavedLogin saved) async {
    _check();
    if (_application != null) throw DiscordSignInError.invalid;
    if (!DiscordDirectory.available ||
        !DiscordDirectory.features.sessions ||
        (saved.connections && !DiscordDirectory.features.connections)) {
      throw DiscordSignInError.unavailable;
    }
    _requestedConnections = saved.connections;
    _application = saved.applicationId;
    _refresh = saved._refresh;
    return _load(DiscordRead.resume, saved.userId);
  }

  @override
  Future<void> Function(DiscordSavedLogin)? onVerified;

  Future<Object?> _identify(String path, String? expected) async {
    final user = await _request(path);
    // Never use a replacement grant unless it still identifies this person.
    if (expected != null) {
      final verified = DiscordDirectory.fromResponses(
        user,
        const [],
        expected: expected,
      );
      // A rotated grant must survive a failed guild or membership request.
      if (_opening == null) await _saveVerified(verified);
    }
    return user;
  }

  Future<void> _saveVerified(DiscordDirectory verified) async {
    final save = onVerified;
    if (save != null) {
      final refresh = _refresh;
      if (refresh == null) throw DiscordSignInError.storage;
      await save(
        DiscordSavedLogin._(
          verified.userId,
          verified.username,
          _application!,
          _requestedConnections,
          refresh,
        ),
      );
    }
    _check();
  }

  Future<String> _browser(
    DiscordAuthorization flow,
    DiscordBrowser open,
  ) async {
    final redirect = DiscordAuthorization.callback;
    final HttpServer server;
    try {
      server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        redirect.port,
      );
    } on SocketException {
      throw DiscordSignInError.callback;
    }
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
            DiscordSignInError? refusal;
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
              } on DiscordSignInError catch (error) {
                refusal = error;
              }
            }
            final accepted = code != null || refusal != null;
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
                if (refusal != null) done.completeError(refusal);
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
      final uri = flow.url;
      try {
        await open(uri).timeout(const Duration(seconds: 15));
      } on DiscordSignInError {
        rethrow;
      } catch (_) {
        throw DiscordSignInError.browser;
      }
      return await done.future.timeout(const Duration(minutes: 3));
    } finally {
      _waiting = null;
      if (identical(server, _listener) || !_closed) {
        _listener = null;
        await server.close(force: true);
      }
    }
  }

  Future<void> _exchange(Map<String, String> form, String? expected) async {
    final started = _clock.elapsed;
    final body = await _request(
      '/api/oauth2/token',
      form: {'client_id': _application!, ...form},
      expected: expected,
    );
    _check();
    if (body is! Map) throw DiscordSignInError.invalid;
    final type = body['token_type'];
    final scope = body['scope'];
    final token = body['access_token'];
    final refresh = body['refresh_token'];
    final duration = body['expires_in'];
    if (type is! String ||
        scope is! String ||
        (_http == null
            ? token is! String || !_validToken(token)
            : token != null) ||
        (refresh != null && (refresh is! String || !_validToken(refresh))) ||
        duration is! int) {
      throw DiscordSignInError.invalid;
    }
    final grant = DiscordGrant.fromMetadata(
      type: type,
      scope: scope,
      seconds: duration,
      includeConnections: _requestedConnections,
    );
    clearMemberships();
    _grant = grant;
    _exchangeStarted = started;
    _access = token as String?;
    // An issuer may keep the existing refresh grant instead of rotating it.
    _refresh = (refresh ?? form['refresh_token']) as String?;
    _renewAt = started + grant.renewAfter;
  }

  static bool _validToken(String token) =>
      token.isNotEmpty &&
      token.length <= 4096 &&
      !token.contains(RegExp(r'[^!-~]'));

  Future<({Object? user, Object? data})> _read(
    DiscordRead read,
    String? expected, {
    String? guildId,
    Map<String, String>? proof,
    DiscordPendingLogin? continuation,
  }) async {
    _check();
    if (!identical(continuation, _opening?.prompt)) {
      throw DiscordSignInError.cancelled;
    }
    final now = _clock.elapsed;
    final plan = DiscordReadPlan(
      read: read,
      expected: expected,
      guildId: guildId,
      directory: _directory ?? _opening?.identity,
      connections: _grant?.connections == true,
      renewable: _refresh != null && _opening == null,
      renewIn: _renewAt == null ? null : _renewAt! - now,
      retryIn: _retryAt == null ? null : _retryAt! - now,
    );
    if (plan.error case final error?) {
      throw DiscordSignInError.values.byName(error);
    }
    if (plan.exchange case final kind?) {
      await _exchange({
        'grant_type': kind,
        if (proof != null) ...proof else 'refresh_token': _refresh!,
      }, expected);
    }
    Object? user;
    if (plan.identify case final path?) {
      try {
        user = await _identify(path, expected);
      } catch (error) {
        if (_directory == null ||
            plan.exchange == null ||
            error == DiscordSignInError.storage) {
          rethrow;
        }
        // An unverified replacement grant must never become usable.
        close();
        throw DiscordSignInError.expired;
      }
    }
    final initial =
        read == DiscordRead.authorize &&
        DiscordDirectory.features.completeSignIn;
    try {
      final data = await _request(
        plan.path!,
        query: plan.query,
        opening: initial,
      );
      _check();
      return (user: user, data: data);
    } catch (error) {
      if (initial && user != null && !_closed && _opening == null) {
        _offerContinuation(user, error);
      }
      rethrow;
    }
  }

  void _offerContinuation(Object user, Object error) {
    final started = _exchangeStarted;
    final renewal = _renewAt;
    final reason = switch (error) {
      DiscordSignInError issue => issue,
      IOException() => DiscordSignInError.unavailable,
      _ => null,
    };
    if (started == null || renewal == null || reason == null) return;
    final now = _clock.elapsed;
    final window = DiscordBrowserPolicy.openingWindow(
      error: reason.name,
      elapsed: now - started,
      renewIn: renewal - now,
      retryIn: retryIn,
    );
    if (window == null) return;
    final identity = DiscordDirectory.fromResponses(user, const []);
    _opening = (
      prompt: DiscordPendingLogin(identity.userId, identity.username, window),
      identity: identity,
      deadline: now + window,
    );
  }

  @override
  Future<DiscordDirectory> refresh(String userId) =>
      _load(DiscordRead.refresh, userId);

  Future<DiscordDirectory> _load(
    DiscordRead read,
    String? expected, {
    Map<String, String>? proof,
    DiscordPendingLogin? continuation,
  }) async {
    final result = await _read(
      read,
      expected,
      proof: proof,
      continuation: continuation,
    );
    final verified = DiscordDirectory.fromResponses(
      result.user,
      result.data,
      expected: expected,
    );
    // A new sign-in is cancellable without saving anything until the
    // initial directory has been retrieved and validated.
    if (expected == null || _opening != null) {
      _check();
      _opening = null;
      await _saveVerified(verified);
    }
    clearMemberships();
    return _directory = verified;
  }

  @override
  Future<DiscordAccess> readAccess(String userId) async {
    if (!DiscordDirectory.features.authorization) {
      throw DiscordSignInError.unavailable;
    }
    final result = await _read(DiscordRead.authorization, userId);
    return DiscordAccess.fromResponse(
      result.data,
      application: _application!,
      expected: userId,
      connections: _requestedConnections,
    );
  }

  @override
  Future<List<DiscordLinkedAccount>> connections(String userId) async {
    final rows = await _read(DiscordRead.connections, userId);
    return DiscordLinkedAccount.fromResponse(rows.data, expected: userId);
  }

  @override
  Future<DiscordMembership> membership(String userId, String guildId) async {
    final member = await _read(DiscordRead.member, userId, guildId: guildId);
    final details = DiscordMembership.fromResponse(
      member.data,
      expected: userId,
      guildId: guildId,
    );
    final directory = _directory;
    if (DiscordDirectory.features.memberCache && directory != null) {
      (_recent ??= DiscordMemberViews(
        directory,
      )).lookup(directory, guildId, replace: details);
    }
    return details;
  }

  Future<Object?> _request(
    String path, {
    Map<String, String>? form,
    Map<String, String>? query,
    String? expected,
    bool opening = false,
    DiscordInviteLink? invite,
  }) async {
    _check();
    if (!_transportChosen) {
      // Preserve configured application HTTP overrides and keep one
      // transport for the entire browser grant, including renewal.
      if (DiscordDirectory.features.nativeHttp &&
          HttpOverrides.current == null) {
        _http = _DiscordHttp();
      }
      _transportChosen = true;
    }
    if (_http case final http?) {
      final Map<String, dynamic> response;
      try {
        response = await http
            .send({
              'path': path,
              if (invite != null) ...{
                'expected': expected,
                'code': invite.code,
              },
              if (form != null) ...{
                'form': form,
                'connections': _requestedConnections,
                'expected': expected,
              },
            })
            .timeout(const Duration(seconds: 30));
      } on TimeoutException {
        close();
        throw DiscordSignInError.timeout;
      } catch (_) {
        close();
        throw DiscordSignInError.invalid;
      }
      _check();
      if (response['error'] case final String error) {
        final issue =
            error == 'expired' &&
                form != null &&
                DiscordDirectory.features.oauthRecovery
            ? response['issue'] as String?
            : null;
        final reason = DiscordSignInError.values.byName(issue ?? error);
        if (reason == DiscordSignInError.rateLimited) {
          _retryAt =
              _clock.elapsed + Duration(seconds: response['seconds'] as int);
        } else if (reason == DiscordSignInError.timeout) {
          if (form == null && (_directory != null || opening)) {
            throw DiscordSignInError.readTimeout;
          }
          close();
        }
        throw reason;
      }
      if (!response.containsKey('ok')) throw DiscordSignInError.invalid;
      return response['ok'];
    }
    final transport = _transport();
    void current() {
      if (!identical(transport, _client)) throw DiscordSignInError.cancelled;
      _check();
    }

    Future<Object?> send() async {
      final uri = invite == null
          ? Uri.https('discord.com', path, query)
          : Uri.https('discord.com', '/api/v10/invites/${invite.code}', const {
              'with_counts': 'true',
            });
      final request = await transport.openUrl(
        form == null ? 'GET' : 'POST',
        uri,
      );
      current();
      request.followRedirects = false;
      if (form != null) {
        request.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/x-www-form-urlencoded',
        );
        request.add(utf8.encode(Uri(queryParameters: form).query));
      } else if (invite == null) {
        final token = _access;
        if (token == null) throw DiscordSignInError.expired;
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      final response = await request.close();
      current();
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        current();
        if (bytes.length + chunk.length > 1024 * 1024) {
          if (invite != null) throw DiscordSignInError.unavailable;
          throw DiscordSignInError.invalid;
        }
        bytes.add(chunk);
      }
      current();
      if (response.statusCode != HttpStatus.ok) {
        if (invite != null &&
            response.statusCode != HttpStatus.tooManyRequests) {
          if (response.statusCode >= 400 && response.statusCode < 500) {
            return null;
          }
          throw DiscordSignInError.unavailable;
        }
        double? retry;
        if (form != null &&
            DiscordDirectory.features.oauthRecovery &&
            (response.statusCode == 400 || response.statusCode == 401)) {
          try {
            final row = jsonDecode(utf8.decode(bytes.takeBytes()));
            final issue = DiscordBrowserPolicy.issue(
              row is Map ? row['error'] : null,
              exchange: true,
            );
            if (issue != null) throw DiscordSignInError.values.byName(issue);
          } on FormatException {
            // Keep the generic refusal, including for non-JSON responses.
          }
        }
        if (response.statusCode == HttpStatus.tooManyRequests) {
          try {
            final row = jsonDecode(utf8.decode(bytes.takeBytes()));
            if (row is Map && row['retry_after'] is num) {
              retry = (row['retry_after'] as num).toDouble();
            }
          } on FormatException {
            // The header or default backoff still applies.
          }
        }
        final failure = DiscordGrant.failure(
          status: response.statusCode,
          exchange: form != null,
          header: double.tryParse(
            response.headers['retry-after']?.firstOrNull ?? '',
          ),
          body: retry,
        );
        if (failure.retryAfter case final delay?) {
          _retryAt = _clock.elapsed + delay;
        }
        throw DiscordSignInError.values.byName(failure.error);
      }
      return jsonDecode(utf8.decode(bytes.takeBytes()));
    }

    try {
      return await send().timeout(const Duration(seconds: 25));
    } on TimeoutException {
      current();
      if (form == null && (_directory != null || opening)) {
        // A read timeout retires only this HTTP client. A late response
        // cannot set the new transport's cooldown. There is no auto-retry.
        _client = null;
        transport.close(force: true);
        throw DiscordSignInError.readTimeout;
      }
      close();
      throw DiscordSignInError.timeout;
    }
  }
}

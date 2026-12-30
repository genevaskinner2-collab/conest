import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/discord/discord_account.dart';
import 'package:conest/src/discord/discord_directory.dart';
import 'package:conest/src/discord/discord_export.dart';
import 'package:conest/src/discord/discord_oauth.dart';
import 'package:flutter_test/flutter_test.dart';

const _app = '100000000000000001';
const _user = '100000000000000002';
const _server = '100000000000000003';

class _LocalHeaders implements HttpHeaders {
  final fields = <String, String>{};
  @override
  ContentType? contentType;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      fields[name] = value.toString();
  @override
  List<String>? operator [](String name) =>
      fields.containsKey(name) ? [fields[name]!] : null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LocalResponse extends Stream<List<int>> implements HttpClientResponse {
  _LocalResponse(this.statusCode, this.data);
  final Object data;
  @override
  int contentLength = -1;
  @override
  final int statusCode;
  @override
  final _LocalHeaders headers = _LocalHeaders();
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.value(
        data is Uint8List ? data as Uint8List : utf8.encode(jsonEncode(data)),
      ).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LocalRequest implements HttpClientRequest {
  _LocalRequest(this.method, this.uri, this.reply);
  @override
  final String method;
  @override
  final Uri uri;
  final _LocalResponse reply;
  @override
  final _LocalHeaders headers = _LocalHeaders();
  @override
  bool followRedirects = true;
  final body = BytesBuilder();
  @override
  void add(List<int> data) => body.add(data);
  @override
  Future<HttpClientResponse> close() async => reply;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LocalHttp implements HttpClient {
  _LocalHttp(this.replies);
  final List<_LocalResponse> replies;
  final requests = <_LocalRequest>[];
  void Function(_LocalRequest)? onOpen;
  bool closed = false;
  @override
  Duration? connectionTimeout;
  @override
  String? userAgent;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final next = _LocalRequest(method, url, replies.removeAt(0));
    requests.add(next);
    onOpen?.call(next);
    return next;
  }

  @override
  void close({bool force = false}) => closed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Connection implements DiscordConnection {
  final login = Completer<DiscordDirectory>();
  final update = Completer<DiscordDirectory>();
  final details = Completer<DiscordMembership>();
  final links = Completer<List<DiscordLinkedAccount>>();
  int linkRequests = 0;
  bool requestedLinks = false;
  int attempts = 0;
  int loads = 0;
  bool closed = false;

  @override
  Future<DiscordDirectory> authorize(
    String applicationId,
    DiscordBrowser open, {
    required bool includeConnections,
  }) {
    requestedLinks = includeConnections;
    attempts++;
    return login.future;
  }

  @override
  Future<List<DiscordLinkedAccount>> connections(String userId) {
    linkRequests++;
    return links.future;
  }

  @override
  Future<DiscordDirectory> refresh(String userId) => update.future;

  @override
  Future<DiscordMembership> membership(String userId, String guildId) {
    loads++;
    return details.future;
  }

  @override
  void close() => closed = true;
}

class _ImageLogin extends _Connection implements DiscordImageLifetime {
  Duration? remaining = const Duration(minutes: 1);
  @override
  Duration? remainingAccess(DiscordDirectory current) => remaining;
}

Map<String, Object?> _stored(
  String user, {
  String rotation = 'grant-one',
  bool links = false,
  String client = _app,
}) => {
  'version': 1,
  'accounts': [
    {
      'id': user,
      'username': 'user-$user',
      'refresh': rotation,
      'connections': links,
      'application': client,
    },
  ],
};

class _Interrupted extends _Connection implements DiscordLoginContinuation {
  @override
  final pending = DiscordPendingLogin(
    _user,
    'person',
    const Duration(minutes: 1),
  );
  int continuations = 0;
  @override
  Future<DiscordDirectory> complete(DiscordPendingLogin prompt) {
    if (!identical(pending, prompt)) throw StateError('wrong prompt');
    continuations++;
    return update.future;
  }
}

class _Vault {
  Map<String, Object?>? data;
  bool fail = false;
  int writes = 0;
  Completer<void>? hold;
  DiscordSessionStore open() => DiscordSessionStore(
    read: () => data,
    write: (next, current) async {
      if (hold != null) await hold!.future;
      if (fail || !current()) throw StateError('unavailable');
      data = next;
      writes++;
    },
  );
}

class _Resuming extends _Connection implements DiscordPersistentConnection {
  _Resuming(
    String id, {
    String rotation = 'grant-one',
    bool links = false,
    String client = _app,
  }) {
    final vault = _Vault()
      ..data = _stored(id, rotation: rotation, links: links, client: client);
    checkpointValue = vault.open().saved.single;
  }
  late DiscordSavedLogin checkpointValue;
  DiscordSavedLogin? resumed;
  @override
  Future<void> Function(DiscordSavedLogin)? onVerified;

  Future<DiscordDirectory> _verified() async {
    final value = await login.future;
    await onVerified?.call(checkpointValue);
    return value;
  }

  @override
  Future<DiscordDirectory> resume(DiscordSavedLogin saved) {
    resumed = saved;
    return _verified();
  }

  @override
  Future<DiscordDirectory> authorize(
    String applicationId,
    DiscordBrowser open, {
    required bool includeConnections,
  }) => _verified();
}

DiscordDirectory _userDirectory(String id) =>
    DiscordDirectory.fromResponses({'id': id, 'username': 'user-$id'}, []);

Future<void> _signIn(
  DiscordAccount account, {
  Object? owner,
  bool accepted = true,
  bool includeConnections = false,
  bool remember = false,
}) => account.connect(
  remember: remember,
  clientId: _app,
  owner: owner ?? account.selection,
  acceptedRisk: accepted,
  includeConnections: includeConnections,
  open: (_) async => throw StateError('Unexpected browser launch'),
);

void main() {
  List<_LocalResponse> syntheticLogin() => [
    _LocalResponse(200, {
      'token_type': 'Bearer',
      'scope': 'identify guilds guilds.members.read',
      'access_token': 'temporary-access',
      'expires_in': 3600,
    }),
    _LocalResponse(200, {'id': _user, 'username': 'user-$_user'}),
    _LocalResponse(200, [
      {'id': _server, 'name': 'Acacia', 'owner': false, 'permissions': '0'},
    ]),
  ];

  test(
    'reviewed browser renewal keeps the chosen login, application and offline copy',
    () async {
      final vault = _Vault()..data = _stored(_user);
      final stored = (vault.data!['accounts'] as List).single as Map;
      final offline = stored['offline'] = {
        'owner': _user,
        'savedAt': 123,
        'servers': [
          {'id': '42', 'name': 'Oak'},
        ],
      };
      final added = _Resuming(_user, rotation: 'grant-two', links: true);
      final removed = _Resuming(_user, rotation: 'grant-three');
      final clients = [added, removed];
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => clients.removeAt(0),
        store: vault.open(),
      );
      final current = accounts.current;
      final saved = accounts.saved.single;
      final owner = current.selection;
      Future<void> renew(
        Object id,
        DiscordSavedLogin entry,
        bool links, {
        bool accepted = true,
      }) => current.reauthorize(
        id,
        entry,
        acceptedRisk: accepted,
        includeConnections: links,
        open: (_) async => throw StateError('unexpected browser launch'),
      );
      await renew(owner, saved, true, accepted: false);
      expect(clients, hasLength(2));
      added.login.complete(_userDirectory(_user));
      await renew(owner, saved, true);
      if (!DiscordDirectory.features.reauthorize) {
        expect(clients, hasLength(2));
        expect(current.directory, isNull);
        expect(vault.writes, 0);
        accounts.dispose();
        return;
      }
      expect(added.resumed, isNull);
      expect(current.canReadConnections, isTrue);
      expect(vault.writes, 1);
      expect(current.savedLogin!.connections, isTrue);
      expect(current.savedLogin!.openServers()!.servers.single.name, 'Oak');
      final first = current.selection;
      expect(first, isNot(same(owner)));
      await renew(owner, current.savedLogin!, false);
      await renew(first, saved, false);
      expect(clients, hasLength(1));
      final pending = renew(first, current.savedLogin!, false);
      expect(current.canReadConnections, isTrue);
      expect(current.replacementOwner, isNotNull);
      removed.login.complete(_userDirectory(_user));
      await pending;
      expect(added.closed, isTrue);
      expect(current.selection, isNot(same(first)));
      expect(current.canReadConnections, isFalse);
      expect(current.savedLogin!.connections, isFalse);
      final updated = (vault.data!['accounts'] as List).single as Map;
      expect(updated['refresh'], 'grant-three');
      expect(updated['offline'], same(offline));
      expect(vault.writes, 2);
      accounts.dispose();
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'a failed, cancelled or stale replacement leaves the old session usable',
    () async {
      if (!DiscordDirectory.features.reauthorize) {
        expect(DiscordDirectory.features.sessions, isTrue);
        return;
      }
      for (final reason in [
        'user',
        'application',
        'scope',
        'directory',
        'cancel',
        'denied',
        'write',
        'stale',
      ]) {
        final vault = _Vault();
        final first = _Resuming(_user)..login.complete(_userDirectory(_user));
        final alternate = _Resuming(
          reason == 'user' ? _server : _user,
          client: reason == 'application' ? _server : _app,
          rotation: 'grant-two',
          links: reason != 'scope',
        );
        final clients = [first, alternate];
        final account = DiscordAccount(
          canConnect: () => true,
          changed: () {},
          connection: () => clients.removeAt(0),
          store: vault.open(),
        );
        await _signIn(account, remember: true);
        final current = account.directory;
        final owner = account.selection;
        final entry = account.savedLogin!;
        final prior = vault.data;
        vault.fail = reason == 'write';
        if (reason == 'stale') vault.hold = Completer<void>();
        final pending = account.reauthorize(
          owner,
          entry,
          acceptedRisk: true,
          includeConnections: true,
          open: (_) async => throw StateError('unexpected browser launch'),
        );
        final turn = account.replacementOwner!;
        if (reason == 'cancel') account.cancelReplacement(turn);
        if (reason == 'denied') {
          alternate.login.completeError(DiscordSignInError.denied);
        } else {
          alternate.login.complete(
            _userDirectory(reason == 'directory' ? _server : _user),
          );
        }
        if (reason == 'stale') {
          await Future<void>.delayed(Duration.zero);
          expect(account.committing, isTrue);
          account.cancelReplacement(turn);
          expect(account.replacementOwner, same(turn));
          vault.data = _stored(_user, rotation: 'newer');
          vault.hold!.complete();
        }
        await pending;
        expect(account.selection, same(owner));
        expect(account.directory, same(current));
        expect(account.savedLogin, same(entry));
        expect(account.canReadConnections, isFalse);
        expect(account.busy, isFalse);
        expect(account.replacementOwner, isNull);
        expect(first.closed, isFalse);
        expect(alternate.closed, isTrue);
        expect(vault.writes, 1);
        if (reason == 'stale') {
          expect(vault.data, _stored(_user, rotation: 'newer'));
        } else {
          expect(vault.data, same(prior));
        }
        account.dispose();
      }
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'picture requests are explicit and use an isolated credential-free CDN connection',
    () async {
      const hash = '0123456789abcdef0123456789abcdef';
      DiscordDirectory directory() => DiscordDirectory.fromResponses(
        {'id': _user, 'username': 'User', 'avatar': 'a_$hash'},
        [
          {
            'id': '11',
            'name': 'Maple',
            'owner': false,
            'permissions': '0',
            'icon': hash,
          },
          {
            'id': '22',
            'name': 'Oak',
            'owner': false,
            'permissions': '0',
            'icon': '../foreign',
          },
        ],
      );
      final data = directory();
      final client = _Connection()..login.complete(data);
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => client,
      );
      final current = accounts.current;
      await _signIn(current);
      final owner = current.selection;
      if (!DiscordDirectory.features.pictures) {
        expect(current.picture(owner, data), isNull);
        expect(current.directory, same(data));
        accounts.dispose();
        return;
      }
      final bytes = Uint8List(33)
        ..setAll(0, [
          137,
          80,
          78,
          71,
          13,
          10,
          26,
          10,
          0,
          0,
          0,
          13,
          73,
          72,
          68,
          82,
          0,
          0,
          0,
          128,
          0,
          0,
          0,
          128,
        ]);
      final connections = <_LocalHttp>[];
      Future<Uint8List?> get(
        DiscordPictureRequest request, {
        bool stop = false,
      }) async {
        final response = _LocalResponse(200, bytes);
        response.headers.contentType = ContentType('image', 'png');
        final http = _LocalHttp([response]);
        if (stop) http.onOpen = (_) => accounts.add(owner);
        connections.add(http);
        return HttpOverrides.runZoned(
          request.load,
          createHttpClient: (_) => http,
        );
      }

      expect(current.picture(owner, data, guild: data.guilds.last), isNull);
      expect(
        current.picture(owner, data, guild: directory().guilds.first),
        isNull,
      );
      expect(current.picture(owner, directory()), isNull);
      final avatar = current.picture(owner, data)!;
      expect(current.picture(owner, data), isNull);
      expect(await get(avatar), bytes);
      expect(await avatar.load(), isNull);
      final icon = current.picture(owner, data, guild: data.guilds.first)!;
      expect(await get(icon), bytes);
      expect(connections.map((http) => http.requests.single.uri.toString()), [
        'https://cdn.discordapp.com/avatars/$_user/a_$hash.png?size=128',
        'https://cdn.discordapp.com/icons/11/$hash.png?size=128',
      ]);
      for (final http in connections) {
        final request = http.requests.single;
        expect(request.method, 'GET');
        expect(request.followRedirects, isFalse);
        expect(request.headers.fields, {HttpHeaders.acceptHeader: 'image/png'});
        expect(request.body.length, 0);
        expect(http.closed, isTrue);
      }
      final pending = current.picture(owner, data)!;
      expect(await get(pending, stop: true), isNull);
      expect(connections.last.closed, isTrue);
      expect(connections.last.requests.single.headers.fields, isEmpty);
      accounts.select(accounts.current.selection, accounts.others.single);
      expect(current.picture(owner, data), isNull);
      expect(client.loads, 0);
      if (DiscordDirectory.features.offline) {
        expect(
          jsonEncode(DiscordOfflineDirectory.capture(data)),
          isNot(contains(hash)),
        );
      }
      accounts.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'banners use only a projected path, an active login and a private native ticket',
    () async {
      const hash = '0123456789abcdef0123456789abcdef';
      final data = DiscordDirectory.fromResponses(
        {'id': _user, 'username': 'User', 'banner': hash},
        [
          {
            'id': '22',
            'name': 'Oak',
            'owner': false,
            'permissions': '0',
            'banner': 'a_$hash',
          },
          {
            'id': '33',
            'name': 'Pine',
            'owner': false,
            'permissions': '0',
            'banner': '../other',
          },
        ],
      );
      final api = _ImageLogin()..login.complete(data);
      final account = DiscordAccount(
        canConnect: () => true,
        changed: () {},
        connection: () => api,
      );
      await _signIn(account);
      try {
        final owner = account.selection;
        DiscordPictureRequest? banner([DiscordGuild? guild]) =>
            account.picture(owner, data, guild: guild, banner: true);
        expect(banner(data.guilds.last), isNull);
        if (!DiscordDirectory.features.nativePictures) {
          expect(data.bannerPath, isNull);
          expect(banner(), isNull);
          expect(banner(data.guilds.first), isNull);
          return;
        }
        expect(data.bannerPath, '/banners/$_user/$hash.png');
        expect(data.guilds.first.bannerPath, '/banners/22/a_$hash.png');
        final bytes = Uint8List(33)
          ..setAll(0, [
            137,
            80,
            78,
            71,
            13,
            10,
            26,
            10,
            0,
            0,
            0,
            13,
            73,
            72,
            68,
            82,
            0,
            0,
            2,
            0,
            0,
            0,
            0,
            128,
          ]);
        expect(DiscordDirectory.acceptsPicture(bytes), isFalse);
        expect(DiscordDirectory.acceptsPicture(bytes, banner: true), isTrue);
        Future<_LocalHttp> read(
          DiscordPictureRequest request, {
          bool expire = false,
        }) async {
          final response = _LocalResponse(200, bytes);
          response.headers.contentType = ContentType('image', 'png');
          final http = _LocalHttp([response]);
          if (expire) http.onOpen = (_) => api.remaining = null;
          expect(request.window, const Duration(minutes: 1));
          final result = await HttpOverrides.runZoned(
            request.load,
            createHttpClient: (_) => http,
          );
          expect(result, expire ? isNull : bytes);
          expect(http.closed, isTrue);
          return http;
        }

        final first = await read(banner()!);
        final second = await read(banner(data.guilds.first)!);
        expect(
          first.requests.single.uri.toString(),
          'https://cdn.discordapp.com/banners/$_user/$hash.png?size=512',
        );
        expect(
          second.requests.single.uri.toString(),
          'https://cdn.discordapp.com/banners/22/a_$hash.png?size=512',
        );
        for (final request in [...first.requests, ...second.requests]) {
          expect(request.method, 'GET');
          expect(request.followRedirects, isFalse);
          expect(request.headers.fields, {
            HttpHeaders.acceptHeader: 'image/png',
          });
          expect(request.body.length, 0);
        }
        final cancelled = await read(banner()!, expire: true);
        expect(cancelled.requests.single.headers.fields, isEmpty);
        expect(banner(), isNull);
        expect(account.directory, same(data));
        final native = DiscordImageRead();
        try {
          // A foreign path fails in the worker before HTTP client creation.
          final rejected = await native.load(
            owner: _user,
            source: '/avatars/22/$hash.png',
          );
          expect(rejected.bytes, isNull);
          expect(rejected.retry, isNull);
        } finally {
          native.close();
        }
      } finally {
        account.dispose();
      }
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'CDN failures never replace a login or bypass the response size limit',
    () async {
      final data = DiscordDirectory.fromResponses({
        'id': _user,
        'username': 'User',
        'avatar': '0123456789abcdef0123456789abcdef',
      }, []);
      final client = _Connection()..login.complete(data);
      final account = DiscordAccount(
        canConnect: () => true,
        changed: () {},
        connection: () => client,
      );
      await _signIn(account);
      if (!DiscordDirectory.features.pictures) {
        expect(data.avatarPath, isNull);
        account.dispose();
        return;
      }
      final header = Uint8List(33)
        ..setAll(0, [
          137,
          80,
          78,
          71,
          13,
          10,
          26,
          10,
          0,
          0,
          0,
          13,
          73,
          72,
          68,
          82,
          0,
          0,
          0,
          128,
          0,
          0,
          0,
          129,
        ]);
      for (final response in [
        _LocalResponse(302, header),
        _LocalResponse(200, header),
        _LocalResponse(200, Uint8List(128 * 1024 + 1)),
        _LocalResponse(200, header)..contentLength = 128 * 1024 + 1,
        _LocalResponse(429, header),
      ]) {
        response.headers.contentType = ContentType('image', 'png');
        final http = _LocalHttp([response]);
        final request = account.picture(account.selection, data)!;
        expect(
          await HttpOverrides.runZoned(
            request.load,
            createHttpClient: (_) => http,
          ),
          isNull,
        );
        expect(http.closed, isTrue);
        expect(account.directory, same(data));
      }
      expect(account.picture(account.selection, data), isNull);
      expect(account.error, isNull);
      account.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'going offline while a request opens prevents the credential write and later reads',
    () async {
      final vault = _Vault()..data = _stored(_user);
      var online = true;
      final http = _LocalHttp(syntheticLogin())..onOpen = (_) => online = false;
      await HttpOverrides.runZoned(() async {
        final accounts = DiscordAccounts(
          canConnect: () => online,
          changed: () {},
          store: vault.open(),
        );
        final current = accounts.current;
        await current.resume(
          current.selection,
          accounts.saved.single,
          acceptedRisk: true,
        );
        expect(current.directory, isNull);
        accounts.dispose();
      }, createHttpClient: (_) => http);
      expect(http.requests, hasLength(1));
      expect(http.requests.first.body.length, 0);
      expect(http.requests.first.headers.fields, isEmpty);
      expect(http.closed, isTrue);
      expect(vault.writes, 0);
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'local Discord export follows the selected user and discards stale pages',
    () async {
      final login = _Connection();
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => login,
      );
      final account = accounts.current;
      final data = DiscordDirectory.fromResponses({
        'id': _user,
        'username': 'person',
      }, []);
      final opening = _signIn(account);
      login.login.complete(data);
      await opening;
      final temp = await Directory.systemTemp.createTemp('discord-export-');
      Future<DiscordExportError?> result(Future<void> work) async {
        try {
          await work;
          return null;
        } on DiscordExportError catch (error) {
          return error;
        }
      }

      try {
        final root = await temp.resolveSymbolicLinks();
        final export = DiscordExport(account, account.selection, root);
        if (!DiscordDirectory.features.localExport) {
          expect(await result(export.read()), DiscordExportError.unavailable);
          return;
        }
        await Directory('$root/Account').create();
        final user = File('$root/Account/user.json');
        await user.writeAsString(jsonEncode({'id': _app}));
        expect(await result(export.read()), DiscordExportError.account);
        await user.writeAsString(jsonEncode({'id': _user}));
        await Directory('$root/Messages/c$_server').create(recursive: true);
        await File(
          '$root/Messages/index.json',
        ).writeAsString(jsonEncode({_server: 'Oak'}));
        await File('$root/Messages/c$_server/messages.json').writeAsString(
          jsonEncode([
            for (var i = 1; i <= 33; i++)
              {
                'ID': i,
                'Contents': 'Line $i',
                if (i == 1) 'Attachments': 'ignored',
              },
          ]),
        );
        await export.read();
        final channel = export.rows.single;
        expect(channel.text, 'Oak');
        await export.read(channel: channel);
        expect(export.rows.length, 32);
        expect(export.rows.first.id, '33');
        expect(export.next, '2');
        await export.read(channel: channel, before: export.next);
        expect(export.rows.single.text, 'Line 1');
        expect(export.rows.single.attached, isTrue);
        expect(export.next, isNull);
        await export.read(channel: channel, query: 'LINE 22');
        expect(export.rows.single.id, '22');
        final switching = result(export.read(channel: channel));
        accounts.add(account.selection);
        accounts.select(accounts.current.selection, data);
        expect(await switching, DiscordExportError.unavailable);
        expect(export.current, isFalse);
        expect(export.rows, isEmpty);
        expect(export.channel, isNull);
        final second = DiscordExport(account, account.selection, root);
        await second.read();
        expect(
          await result(second.read(channel: channel)),
          DiscordExportError.unavailable,
        );
        await user.writeAsString(jsonEncode({'id': _app}));
        expect(
          await result(second.read(channel: second.rows.single)),
          DiscordExportError.account,
        );
        expect(second.rows, isEmpty);
        await user.writeAsString(jsonEncode({'id': _user}));
        final closing = result(second.read());
        second.close();
        expect(await closing, DiscordExportError.unavailable);
        expect(second.rows, isEmpty);
      } finally {
        accounts.dispose();
        await temp.delete(recursive: true);
      }
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'server profile photos require this grant and the last membership sample',
    () async {
      const hash = 'a_0123456789abcdef0123456789abcdef';
      final vault = _Vault()..data = _stored(_user);
      final http = _LocalHttp([
        ...syntheticLogin(),
        for (var i = 0; i < 2; i++)
          _LocalResponse(200, {
            'roles': [],
            'avatar': hash,
            'banner': hash,
            'user': {'id': _user},
          }),
      ]);
      await HttpOverrides.runZoned(() async {
        final accounts = DiscordAccounts(
          canConnect: () => true,
          changed: () {},
          store: vault.open(),
        );
        final current = accounts.current;
        await current.resume(
          current.selection,
          accounts.saved.single,
          acceptedRisk: true,
        );
        final owner = current.selection;
        final data = current.directory!;
        final guild = data.guilds.single;
        final first = (await current.membership(data, guild))!;
        DiscordPictureRequest? photo(DiscordMembership sample) =>
            current.picture(owner, data, guild: guild, membership: sample);
        expect(current.picture(owner, data, membership: first), isNull);
        final sample = (await current.membership(data, guild, refresh: true))!;
        expect(photo(first), isNull);
        expect(
          current.picture(
            owner,
            data,
            guild: guild,
            membership: first,
            banner: true,
          ),
          isNull,
        );
        if (DiscordDirectory.features.nativePictures) {
          expect(
            sample.bannerPath,
            '/guilds/$_server/users/$_user/banners/$hash.png',
          );
          final preview = current.picture(
            owner,
            data,
            guild: guild,
            membership: sample,
            banner: true,
          )!;
          final cdn = _LocalHttp([_LocalResponse(404, {})]);
          expect(
            await HttpOverrides.runZoned(
              preview.load,
              createHttpClient: (_) => cdn,
            ),
            isNull,
          );
          expect(
            cdn.requests.single.uri.toString(),
            'https://cdn.discordapp.com/guilds/$_server/users/$_user/banners/$hash.png?size=512',
          );
          expect(cdn.closed, isTrue);
        }
        expect(
          photo(
            DiscordMembership.fromResponse(
              {'roles': [], 'avatar': hash},
              expected: _user,
              guildId: _server,
            ),
          ),
          isNull,
        );
        if (DiscordDirectory.features.memberAvatar) {
          expect(
            sample.avatarPath,
            '/guilds/$_server/users/$_user/avatars/$hash.png',
          );
          final request = photo(sample)!;
          final cdn = _LocalHttp([_LocalResponse(404, {})]);
          expect(
            await HttpOverrides.runZoned(
              request.load,
              createHttpClient: (_) => cdn,
            ),
            isNull,
          );
          final sent = cdn.requests.single;
          expect(
            sent.uri.toString(),
            'https://cdn.discordapp.com/guilds/$_server/users/$_user/avatars/$hash.png?size=128',
          );
          expect(sent.followRedirects, isFalse);
          expect(sent.headers.fields, {HttpHeaders.acceptHeader: 'image/png'});
          expect(cdn.closed, isTrue);
        } else {
          expect(sample.avatarPath, isNull);
          expect(photo(sample), isNull);
        }
        accounts.add(owner);
        expect(photo(sample), isNull);
        accounts.dispose();
      }, createHttpClient: (_) => http);
      expect(http.replies, isEmpty);
      expect(vault.writes, 0);
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'public Discord invite review is explicit, bounded and never sends the user grant',
    () async {
      final vault = _Vault()..data = _stored(_user);
      final supported = DiscordDirectory.features.serverInvite;
      final data = {
        'type': 0,
        'code': 'Ab_3',
        'guild': {'id': _server, 'name': 'Acacia'},
        'channel': {'id': '71', 'name': 'welcome'},
        'approximate_member_count': 27,
        'expires_at': '2099-01-03T02:00:00+02:00',
      };
      final http = _LocalHttp([
        ...syntheticLogin(),
        if (supported) ...[
          _LocalResponse(200, data),
          _LocalResponse(200, {...data, 'code': 'different'}),
          _LocalResponse(200, {...data, 'target_type': 2}),
          _LocalResponse(200, {...data, 'type': 1}),
          _LocalResponse(200, {...data, 'expires_at': '2099-01-03'}),
          _LocalResponse(401, {}),
          _LocalResponse(404, {}),
          _LocalResponse(429, {'retry_after': 180}),
        ],
      ]);
      await HttpOverrides.runZoned(() async {
        final accounts = DiscordAccounts(
          canConnect: () => true,
          changed: () {},
          store: vault.open(),
        );
        final current = accounts.current;
        await current.resume(
          current.selection,
          accounts.saved.single,
          acceptedRisk: true,
        );
        final directory = current.directory!;
        final owner = current.selection;
        final link = DiscordInviteLink.parse(' https://discord.gg/Ab_3 ');
        expect(current.canReviewInvites, supported);
        if (!supported) {
          expect(link, isNull);
          accounts.dispose();
          return;
        }
        for (final raw in [
          'discord.gg/a?event=2',
          'https://discord.gg.other/a',
          'invite with spaces',
          '/abc',
          'https://discord.com/channels/1',
        ]) {
          expect(DiscordInviteLink.parse(raw), isNull);
        }
        expect(link!.external.toString(), 'https://discord.com/invite/Ab_3');
        expect(await current.reviewInvite(Object(), directory, link), isNull);
        expect(
          await current.reviewInvite(owner, _userDirectory(_user), link),
          isNull,
        );
        expect(http.requests.length, 3);
        Future<DiscordServerInvite?> check() =>
            current.reviewInvite(owner, directory, link);
        final invite = (await check())!;
        expect(invite.guildId, _server);
        expect(invite.guildName, 'Acacia');
        expect(invite.channel, 'welcome');
        expect(invite.members, 27);
        expect(invite.guest, isFalse);
        expect(invite.expires, DateTime.utc(2099, 1, 3));
        for (var i = 0; i < 6; i++) {
          expect(await check(), isNull);
          expect(current.error, isNull);
          expect(current.directory, same(directory));
        }
        expect(await check(), isNull);
        expect(current.error, DiscordSignInError.rateLimited);
        expect(await check(), isNull);
        expect(http.requests.length, 11);
        for (final request in http.requests.skip(3)) {
          expect(request.method, 'GET');
          expect(
            request.uri.toString(),
            'https://discord.com/api/v10/invites/Ab_3?with_counts=true',
          );
          expect(request.followRedirects, isFalse);
          expect(request.headers.fields, isEmpty);
          expect(request.body.length, 0);
        }
        accounts.add(owner);
        expect(current.inviteWindow(owner, directory), isNull);
        expect(await check(), isNull);
        accounts.dispose();
      }, createHttpClient: (_) => http);
      expect(http.replies, isEmpty);
      expect(vault.writes, 0);
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'recent Discord membership stays with one active browser grant and server list',
    () async {
      final vault = _Vault()..data = _stored(_user);
      final cached = DiscordDirectory.features.memberCache;
      _LocalResponse member(String name) => _LocalResponse(200, {
        'roles': [],
        'nick': name,
        'user': {'id': _user},
      });
      final http = _LocalHttp([
        ...syntheticLogin(),
        member('first'),
        if (!cached) member('first'),
        member('updated'),
        _LocalResponse(403, {}),
        member('restored'),
        member('returned'),
        ...syntheticLogin().skip(1),
        member('refreshed'),
      ]);
      await HttpOverrides.runZoned(() async {
        final accounts = DiscordAccounts(
          canConnect: () => true,
          changed: () {},
          store: vault.open(),
        );
        final current = accounts.current;
        await current.resume(
          current.selection,
          accounts.saved.single,
          acceptedRisk: true,
        );
        final first = current.directory!;
        final server = first.guilds.single;
        Future<DiscordMembership?> read({bool refresh = false}) =>
            current.membership(first, server, refresh: refresh);
        final sample = await read();
        expect(sample?.nickname, 'first');
        final owner = current.selection;
        DiscordMemberChecks? checks() =>
            current.checkedMemberships(owner, first);
        expect(current.checkedMemberships(Object(), first), isNull);
        if (DiscordDirectory.features.memberChecks) {
          final page = checks()!;
          expect(page.entries.single, same(sample));
          expect(page.validFor.inMilliseconds, inInclusiveRange(1, 120000));
        } else {
          expect(checks(), isNull);
        }
        expect(identical(sample, await read()), cached);
        expect(http.requests.length, cached ? 4 : 5);
        expect((await read(refresh: true))?.nickname, 'updated');
        expect(await read(refresh: true), isNull);
        expect(current.error, DiscordSignInError.denied);
        expect(checks(), isNull);
        expect((await read())?.nickname, 'restored');
        accounts.add(current.selection);
        expect(checks(), isNull);
        expect(await read(), isNull);
        accounts.select(accounts.current.selection, first);
        expect(checks(), isNull);
        expect(current.checkedMemberships(current.selection, first), isNull);
        expect((await read())?.nickname, 'returned');
        await current.refresh(first);
        final next = current.directory!;
        expect(current.checkedMemberships(current.selection, next), isNull);
        expect(await read(), isNull);
        expect(await current.membership(next, server), isNull);
        final result = await current.membership(next, next.guilds.single);
        expect(result?.nickname, 'refreshed');
        expect(result?.ownerId, _user);
        accounts.dispose();
        expect(await current.membership(next, next.guilds.single), isNull);
      }, createHttpClient: (_) => http);
      expect(http.replies, isEmpty);
      expect(http.closed, isTrue);
      expect(vault.writes, 0);
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'a timed-out directory read can retry without reauthorizing or reusing the failed socket',
    () async {
      final vault = _Vault()..data = _stored(_user);
      final first = _LocalHttp([...syntheticLogin(), _LocalResponse(200, {})])
        ..onOpen = (req) {
          if (req.uri.path.endsWith('/member')) {
            throw TimeoutException('test read');
          }
        };
      final next = _LocalHttp([
        _LocalResponse(200, {'roles': [], 'nick': 'new'}),
      ]);
      final clients = [first, next];
      await HttpOverrides.runZoned(() async {
        final accounts = DiscordAccounts(
          canConnect: () => true,
          changed: () {},
          store: vault.open(),
        );
        final current = accounts.current;
        await current.resume(
          current.selection,
          accounts.saved.single,
          acceptedRisk: true,
        );
        final active = current.directory!;
        final member = active.guilds.single;
        expect(await current.membership(active, member), isNull);
        expect(first.closed, isTrue);
        expect(current.directory, same(active));
        expect((await current.membership(active, member))?.nickname, 'new');
        expect(
          next.requests.single.uri.path,
          '/api/v10/users/@me/guilds/$_server/member',
        );
        expect(current.error, isNull);
        accounts.dispose();
      }, createHttpClient: (_) => clients.removeAt(0));
      expect(next.closed, isTrue);
      expect(vault.writes, 0);
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'saving server names is separate from remembering a login and survives only within that account',
    () async {
      final vault = _Vault();
      var online = true;
      final initial = _Resuming(_user);
      final renewed = _Resuming(_user, rotation: 'grant-two');
      final clients = [initial, renewed];
      final accounts = DiscordAccounts(
        canConnect: () => online,
        changed: () {},
        connection: () => clients.removeAt(0),
        store: vault.open(),
      );
      final first = accounts.current;
      final directory = DiscordDirectory.fromResponses(
        {'id': _user, 'username': 'user-$_user'},
        [
          {
            'id': _server,
            'name': 'Park',
            'owner': true,
            'permissions': '8',
            'approximate_member_count': 42,
          },
        ],
      );
      initial.login.complete(directory);
      await _signIn(first, remember: true);
      final saved = first.savedLogin!;
      expect(saved.hasServers, isFalse);
      await first.saveServers(
        first.selection,
        saved,
        directory: _userDirectory(_user),
      );
      expect(vault.writes, 1);
      await first.saveServers(first.selection, saved, directory: directory);
      if (!DiscordDirectory.features.offline) {
        expect(vault.writes, 1);
        expect(first.savedLogin!.hasServers, isFalse);
        accounts.dispose();
        return;
      }
      expect(vault.writes, 2);
      final storage =
          ((vault.data!['accounts'] as List).single as Map)['offline'] as Map;
      expect(storage['owner'], _user);
      expect(storage['servers'], [
        {'id': _server, 'name': 'Park'},
      ]);
      expect(
        () => DiscordOfflineDirectory.read(_app, storage),
        throwsFormatException,
      );
      accounts.retire();
      online = false;
      final offline = accounts.saved.single;
      expect(offline.hasServers, isTrue);
      final rows = offline.openServers()!.servers;
      expect(rows.single.id, _server);
      expect(rows.single.name, 'Park');
      expect(renewed.resumed, isNull);
      await accounts.current.saveServers(first.selection, offline);
      expect(vault.writes, 2);
      online = true;
      renewed.login.complete(_userDirectory(_user));
      await accounts.current.resume(
        accounts.current.selection,
        offline,
        acceptedRisk: true,
      );
      expect(accounts.current.directory!.guilds, isEmpty);
      expect(
        accounts.current.savedLogin!.openServers()!.servers.single.name,
        'Park',
      );
      expect(vault.writes, 3);
      accounts.retire();
      online = false;
      await accounts.current.saveServers(
        accounts.current.selection,
        accounts.saved.single,
      );
      expect(accounts.saved.single.hasServers, isFalse);
      expect(vault.data, _stored(_user, rotation: 'grant-two'));
      accounts.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'favorites are account-local and persist only with explicit offline updates',
    () async {
      final vault = _Vault();
      final initial = _Resuming(_user);
      final renewed = _Resuming(_user, rotation: 'grant-two');
      final clients = [initial, renewed];
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => clients.removeAt(0),
        store: vault.open(),
      );
      DiscordDirectory directory(String user, List<String> ids) =>
          DiscordDirectory.fromResponses(
            {'id': user, 'username': 'user-$user'},
            [
              for (final id in ids)
                {
                  'id': id,
                  'name': 'Room $id',
                  'owner': false,
                  'permissions': '0',
                },
            ],
          );
      final first = accounts.current;
      final data = directory(_user, ['11', '22', '33']);
      initial.login.complete(data);
      await _signIn(first, remember: true);
      if (!DiscordDirectory.features.favorites) {
        expect(first.favorites, isNull);
        expect(first.directory, same(data));
        accounts.dispose();
        return;
      }
      final before = first.favorites!;
      final owner = first.selection;
      void pin(int index) =>
          first.setFavorite(owner, first.favorites!, data.guilds[index], true);
      pin(1);
      pin(2);
      first.setFavorite(owner, before, data.guilds[0], true);
      expect(first.favorites!.ids, ['33', '22']);
      expect(first.favorites!.ordered.map((row) => row.id), ['33', '22', '11']);
      expect(vault.writes, 1);
      expect(first.savedLogin!.hasServers, isFalse);
      final foreign = directory(_app, ['11', '22', '33']);
      expect(
        () => DiscordFavorites.open(foreign, previous: first.favorites),
        throwsFormatException,
      );
      expect(
        () => DiscordOfflineDirectory.capture(
          foreign,
          favorites: first.favorites,
        ),
        throwsFormatException,
      );
      first.setFavorite(owner, first.favorites!, foreign.guilds.first, true);
      expect(first.favorites!.ids, ['33', '22']);
      await first.saveServers(owner, first.savedLogin!, directory: data);
      final saved = first.savedLogin!.openServers()!;
      expect(saved.favorites, ['33', '22']);
      expect(saved.ordered.map((r) => r.id), ['33', '22', '11']);
      expect(saved.servers.map((r) => r.id), ['11', '22', '33']);
      expect(
        () => DiscordFavorites.open(foreign, saved: saved),
        throwsFormatException,
      );
      first.setFavorite(owner, first.favorites!, data.guilds.last, false);
      expect(first.favorites!.ids, ['22']);
      expect(vault.writes, 2);
      accounts.retire();
      expect(first.favorites, isNull);
      final next = accounts.current;
      final replaced = directory(_user, ['11', '22', '33']);
      renewed.login.complete(replaced);
      await next.resume(
        next.selection,
        accounts.saved.single,
        acceptedRisk: true,
      );
      expect(next.favorites!.ids, ['33', '22']);
      expect(next.savedLogin!.openServers()!.favorites, ['33', '22']);
      renewed.update.complete(directory(_user, ['11', '22', '44']));
      await next.refresh(replaced);
      expect(next.favorites!.ids, ['22']);
      expect(next.favorites!.ordered.first.id, '22');
      expect(next.savedLogin!.openServers()!.favorites, ['33', '22']);
      accounts.add(next.selection);
      expect(accounts.current.favorites, isNull);
      final parked = next.favorites!;
      next.setFavorite(next.selection, parked, parked.ordered.first, false);
      expect(next.favorites, same(parked));
      accounts.select(accounts.current.selection, accounts.others.single);
      expect(accounts.current.favorites, same(parked));
      accounts.dispose();
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'server browsing combines permissions, exact IDs, categories and approximate counts',
    () {
      final directory = DiscordDirectory.fromResponses(
        {'id': _user, 'username': 'person'},
        [
          {
            'id': '53',
            'name': 'Birch',
            'owner': false,
            'permissions': '16',
            'features': ['COMMUNITY'],
            'approximate_member_count': 0,
          },
          {
            'id': '92',
            'name': 'Elm',
            'owner': true,
            'permissions': '0',
            'features': ['VERIFIED'],
            'approximate_member_count': 2,
            'approximate_presence_count': 2,
          },
          {'id': '13', 'name': 'Maple', 'owner': false, 'permissions': '0'},
          {
            'id': '19',
            'name': 'Ёж',
            'owner': false,
            'permissions': '8',
            'approximate_member_count': 20,
            'approximate_presence_count': 1,
          },
        ],
      );
      Iterable<String> ids(List<DiscordGuild> rows) => rows.map((g) => g.id);
      expect(ids(directory.findServers(text: '  ё ')), ['19']);
      expect(ids(directory.findServers(text: '13')), ['13']);
      expect(directory.findServers(text: '9'), isEmpty);
      expect(ids(directory.findServers(managed: true)), ['92', '19']);
      expect(
        ids(directory.findServers(privilege: DiscordPrivilege.manageChannels)),
        DiscordDirectory.features.privileges ? ['53', '92', '19'] : isEmpty,
      );
      if (!DiscordDirectory.features.serverQuery) return;
      expect(ids(directory.findServers(order: DiscordServerOrder.members)), [
        '19',
        '92',
        '53',
        '13',
      ]);
      expect(ids(directory.findServers(order: DiscordServerOrder.online)), [
        '92',
        '19',
        '53',
        '13',
      ]);
      expect(ids(directory.findServers(order: DiscordServerOrder.newest)), [
        '92',
        '53',
        '19',
        '13',
      ]);
      expect(
        ids(directory.findServers(group: DiscordServerGroup.administrator)),
        ['92', '19'],
      );
      expect(
        ids(
          directory.findServers(
            group: DiscordServerGroup.verified,
            managed: true,
          ),
        ),
        ['92'],
      );
      expect(
        directory.findServers(
          group: DiscordServerGroup.community,
          managed: true,
        ),
        isEmpty,
      );
      final favorites = DiscordFavorites.open(
        directory,
      ).change(directory.guilds.first, true);
      expect(
        ids(
          directory.findServers(
            order: DiscordServerOrder.members,
            favorites: favorites,
          ),
        ),
        ['53', '19', '92', '13'],
      );
      expect(
        ids(
          directory.findServers(
            text: 'birch',
            order: DiscordServerOrder.members,
            favorites: favorites,
          ),
        ),
        ['53'],
      );
      expect(
        ids(
          directory.findServers(
            text: '13',
            order: DiscordServerOrder.members,
            favorites: favorites,
          ),
        ),
        ['13'],
      );
      expect(
        directory.findServers(
          text: '13',
          favoritesOnly: true,
          favorites: favorites,
        ),
        isEmpty,
      );
      expect(
        () => _userDirectory(_app).findServers(favorites: favorites),
        throwsFormatException,
      );
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'server search keeps ordinal positions across every native batch',
    () {
      final directory = DiscordDirectory.fromResponses(
        {'id': _user, 'username': 'person'},
        [
          for (var i = 1; i <= 200; i++)
            {
              'id': '${1000 + i}',
              'name': 'Office ${i.toString().padLeft(3, "0")} · Ёж',
              'owner': false,
              'permissions': '0',
            },
        ],
      );
      expect(
        directory.findServers(text: 'ЁЖ'),
        orderedEquals(directory.guilds),
      );
      expect(
        directory.findServers(text: '1200').single,
        same(directory.guilds.last),
      );
      expect(
        directory.findServers(text: 'office 064').single,
        same(directory.guilds[63]),
      );
      expect(
        directory.findServers(text: 'office 127').single,
        same(directory.guilds[126]),
      );
      expect(directory.findServers(text: 'z' * 5000), isEmpty);
      expect(directory.findServers(text: 'private'), isEmpty);
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'server changes are account-bound and ignore permissions, order and counts',
    () {
      if (!DiscordDirectory.features.offline) {
        expect(DiscordDirectory.features.changes, isFalse);
        return;
      }
      final saved = DiscordOfflineDirectory.read(_user, {
        'owner': _user,
        'savedAt': 123,
        'servers': [
          {'id': '11', 'name': 'Maple'},
          {'id': '22', 'name': 'Elm'},
          {'id': '33', 'name': 'Apple'},
        ],
      });
      final active = DiscordDirectory.fromResponses(
        {'id': _user, 'username': 'person'},
        [
          {
            'id': '33',
            'name': 'Apple',
            'owner': true,
            'permissions': '8',
            'approximate_member_count': 10,
          },
          {'id': '44', 'name': 'Elm', 'owner': false, 'permissions': '0'},
          {'id': '11', 'name': 'maple', 'owner': false, 'permissions': '0'},
        ],
      );
      final changes = saved.changes(_user, active);
      if (!DiscordDirectory.features.changes) {
        expect(changes, isNull);
        return;
      }
      expect(changes, [
        (previous: null, current: (id: '44', name: 'Elm')),
        (
          previous: (id: '11', name: 'Maple'),
          current: (id: '11', name: 'maple'),
        ),
        (previous: (id: '22', name: 'Elm'), current: null),
      ]);
      expect(
        saved
            .changes(_user, _userDirectory(_user))!
            .map((change) => change.previous!.id),
        ['33', '22', '11'],
      );
      expect(() => saved.changes(_app, active), throwsFormatException);
      expect(
        () => saved.changes(_user, _userDirectory(_app)),
        throwsFormatException,
      );
      expect(saved.servers.last.name, 'Maple');
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'native capability announcements require each supported v1 operation',
    () {
      final features = DiscordDirectory.features;
      expect(features.directory, isTrue);
      if (features.advertised) {
        expect(features.grant, isTrue);
        expect(features.connections, isTrue);
        expect(features.requests, isTrue);
        expect(features.sessions, isTrue);
        expect(features.sharing, isTrue);
        expect(features.badges, isTrue);
        expect(features.appearance, isTrue);
      }
      DiscordReadPlan plan(
        DiscordRead read, {
        String? guild,
        bool allowed = false,
        Duration? blocked,
      }) {
        final directory = DiscordDirectory.fromResponses(
          {'id': _user, 'username': 'me'},
          [
            {
              'id': _server,
              'name': 'guild',
              'owner': false,
              'permissions': '0',
            },
          ],
        );
        return DiscordReadPlan(
          read: read,
          directory: directory,
          expected: _user,
          guildId: guild,
          connections: allowed,
          renewable: true,
          renewIn: Duration.zero,
          retryIn: blocked,
        );
      }

      expect(plan(DiscordRead.connections).error, 'denied');
      expect(plan(DiscordRead.member, guild: _user).error, 'invalid');
      expect(
        plan(
          DiscordRead.refresh,
          blocked: const Duration(microseconds: 1),
        ).error,
        'rateLimited',
      );
      final accepted = plan(DiscordRead.member, guild: _server);
      expect(accepted.exchange, 'refresh_token');
      expect(accepted.identify, '/api/v10/users/@me');
      expect(accepted.path, '/api/v10/users/@me/guilds/$_server/member');
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'the native request sequence dispatches directory reads and honors the server cooldown',
    () async {
      final vault = _Vault()..data = _stored(_user, links: true);
      final http = _LocalHttp([
        _LocalResponse(200, {
          'token_type': 'Bearer',
          'scope': 'identify guilds guilds.members.read connections',
          'access_token': 'temporary-access',
          'expires_in': 3600,
        }),
        _LocalResponse(200, {'id': _user, 'username': 'user-$_user'}),
        _LocalResponse(200, [
          {'id': _server, 'name': 'Acacia', 'owner': false, 'permissions': '0'},
        ]),
        _LocalResponse(200, {
          'user': {'id': _user},
          'roles': [_server, '44'],
          'nick': 'alias',
        }),
        _LocalResponse(200, [
          {
            'id': 'service-id',
            'name': 'linked',
            'type': 'github',
            'verified': true,
            'visibility': 0,
          },
        ]),
        if (DiscordDirectory.features.authorization)
          _LocalResponse(200, {
            'application': {'id': _app, 'name': 'Viewer'},
            'user': {'id': _user},
            'scopes': [
              'guilds',
              'identify',
              'connections',
              'guilds.members.read',
            ],
            'expires': '2027-01-03T00:00:00+00:00',
          }),
        _LocalResponse(429, {'retry_after': 180}),
      ]);
      await HttpOverrides.runZoned(() async {
        final accounts = DiscordAccounts(
          canConnect: () => true,
          changed: () {},
          store: vault.open(),
        );
        final current = accounts.current;
        await current.resume(
          current.selection,
          accounts.saved.single,
          acceptedRisk: true,
        );
        final directory = current.directory!;
        final member = await current.membership(
          directory,
          directory.guilds.single,
        );
        expect(member?.nickname, 'alias');
        expect(member?.roleCount, 1);
        expect((await current.connections(directory))?.single.name, 'linked');
        final access = await current.reviewAccess(directory);
        if (DiscordDirectory.features.authorization) {
          expect(access?.name, 'Viewer');
          expect(access?.applicationId, _app);
          expect(access?.connections, isTrue);
          expect(access?.expires, DateTime.utc(2027, 1, 3));
        } else {
          expect(current.canReviewAccess, isFalse);
          expect(access, isNull);
        }
        expect(await current.connections(directory), isNull);
        expect(current.error, DiscordSignInError.rateLimited);
        final retry = current.retryAt!;
        expect(
          retry.isAfter(DateTime.now().add(const Duration(minutes: 2))),
          isTrue,
        );
        await current.refresh(directory);
        expect(current.error, DiscordSignInError.rateLimited);
        expect(current.directory, same(directory));
        final cached = await current.membership(
          directory,
          directory.guilds.single,
        );
        expect(
          cached,
          DiscordDirectory.features.memberCache ? same(member) : isNull,
        );
        expect(
          await current.membership(
            directory,
            directory.guilds.single,
            refresh: true,
          ),
          isNull,
        );
        expect(await current.connections(directory), isNull);
        expect(await current.reviewAccess(directory), isNull);
        accounts.add(current.selection);
        expect(current.retryAt, isNull);
        expect(accounts.current.retryAt, isNull);
        accounts.select(accounts.current.selection, directory);
        expect(current.retryAt, same(retry));
        expect(await current.connections(directory), isNull);
        accounts.dispose();
        expect(current.retryAt, isNull);
      }, createHttpClient: (_) => http);
      expect(vault.writes, 0);
      expect(http.requests.map((req) => req.uri.path), [
        '/api/oauth2/token',
        '/api/v10/users/@me',
        '/api/v10/users/@me/guilds',
        '/api/v10/users/@me/guilds/$_server/member',
        '/api/v10/users/@me/connections',
        if (DiscordDirectory.features.authorization) '/api/v10/oauth2/@me',
        '/api/v10/users/@me/connections',
      ]);
      expect(http.requests[2].uri.queryParameters, {
        'with_counts': 'true',
        'limit': '200',
      });
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'interrupted Discord sign-in expires with the original grant and cannot renew',
    () {
      final window = DiscordBrowserPolicy.openingWindow(
        error: 'unavailable',
        elapsed: const Duration(seconds: 100),
        renewIn: const Duration(hours: 1),
        retryIn: null,
      );
      expect(
        window,
        DiscordDirectory.features.completeSignIn
            ? const Duration(seconds: 80)
            : null,
      );
      for (final (error, delay) in [
        ('denied', 0),
        ('offline', 0),
        ('invalid', 0),
        ('rateLimited', 81),
      ]) {
        expect(
          DiscordBrowserPolicy.openingWindow(
            error: error,
            elapsed: const Duration(seconds: 100),
            renewIn: const Duration(hours: 1),
            retryIn: Duration(seconds: delay),
          ),
          isNull,
        );
      }
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'interrupted Discord sign-in stays unpublished through cancel, retry or a changed user',
    () async {
      for (final result in ['cancel', 'stale', 'different', 'failed', 'done']) {
        final client = _Interrupted();
        final accounts = DiscordAccounts(
          canConnect: () => true,
          changed: () {},
          connection: () => client,
        );
        final account = accounts.current;
        final opening = _signIn(account);
        client.login.completeError(DiscordSignInError.unavailable);
        await opening;
        final owner = account.selection;
        expect(accounts.signedIn, isFalse);
        expect(account.directory, isNull);
        expect(account.incarnation, isNull);
        expect(account.canReadConnections, isFalse);
        expect(client.continuations, 0);
        if (!DiscordDirectory.features.completeSignIn) {
          expect(client.closed, isTrue);
          expect(account.pendingLogin, isNull);
          accounts.dispose();
          continue;
        }
        final prompt = account.pendingLogin!;
        expect(prompt.userId, _user);
        await account.completeLogin(Object(), prompt);
        await account.completeLogin(
          owner,
          DiscordPendingLogin(_user, 'person', prompt.window),
        );
        expect(client.continuations, 0);
        if (result == 'cancel') {
          await account.disconnect(owner);
          await account.completeLogin(owner, prompt);
          expect(client.continuations, 0);
        } else {
          final active = account.completeLogin(owner, prompt);
          await account.completeLogin(owner, prompt);
          expect(client.continuations, 1);
          if (result == 'stale') accounts.retire();
          if (result == 'failed') {
            client.update.completeError(DiscordSignInError.unavailable);
          } else {
            client.update.complete(
              _userDirectory(result == 'different' ? _server : _user),
            );
          }
          await active;
          await account.completeLogin(owner, prompt);
          expect(client.continuations, 1);
        }
        expect(account.pendingLogin, isNull);
        expect(client.closed, result != 'done');
        expect(account.directory?.userId, result == 'done' ? _user : null);
        expect(accounts.signedIn, result == 'done');
        accounts.dispose();
      }
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'public-client refusal explains recovery without replacing a saved grant',
    () async {
      final modern = DiscordDirectory.features.oauthRecovery;
      for (final (code, issue) in [
        ('invalid_client', DiscordSignInError.application),
        ('unauthorized_client', DiscordSignInError.application),
        ('invalid_scope', DiscordSignInError.scope),
        ('invalid_grant', DiscordSignInError.expired),
        ('unknown', DiscordSignInError.expired),
      ]) {
        final vault = _Vault()..data = _stored(_user, links: true);
        final http = _LocalHttp([
          _LocalResponse(400, {'error': code, 'error_description': 'ignored'}),
        ]);
        await HttpOverrides.runZoned(() async {
          final accounts = DiscordAccounts(
            canConnect: () => true,
            changed: () {},
            store: vault.open(),
          );
          final account = accounts.current;
          final saved = accounts.saved.single;
          final expected = modern ? issue : DiscordSignInError.expired;
          await account.resume(account.selection, saved, acceptedRisk: true);
          expect(account.error, expected);
          expect(account.directory, isNull);
          expect(
            account.needsSignIn(saved),
            expected == DiscordSignInError.expired &&
                DiscordDirectory.features.reauthorize,
          );
          expect(accounts.saved.single, same(saved));
          expect(http.requests.length, 1);
          expect(http.closed, isTrue);
          expect(vault.writes, 0);
          accounts.dispose();
          expect(account.needsSignIn(saved), isFalse);
        }, createHttpClient: (_) => http);
      }
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test('only a bound callback can explain an OAuth refusal', () {
    for (final (code, issue) in [
      ('invalid_scope', DiscordSignInError.scope),
      ('unauthorized_client', DiscordSignInError.application),
      ('server_error', DiscordSignInError.unavailable),
      ('access_denied', DiscordSignInError.denied),
      ('unknown private text', DiscordSignInError.denied),
    ]) {
      final flow = DiscordAuthorization(_app);
      final params = {
        'iss': 'https://discord.com',
        'state': flow.url.queryParameters['state']!,
        'error': code,
        'error_description': 'ignored',
      };
      final callback = DiscordAuthorization.callback;
      expect(
        flow.receive(
          callback.replace(queryParameters: {...params, 'state': 'old'}),
        ),
        isNull,
      );
      final denial = callback.replace(queryParameters: params);
      expect(
        () => flow.receive(denial),
        throwsA(
          equals(
            DiscordDirectory.features.oauthRecovery
                ? issue
                : DiscordSignInError.denied,
          ),
        ),
      );
      expect(flow.receive(denial), isNull);
    }
  });

  test(
    'renewal survives a failed guild fetch only for the verified person',
    () async {
      for (final verified in [true, false]) {
        final vault = _Vault()..data = _stored(_user);
        final http = _LocalHttp([
          _LocalResponse(200, {
            'token_type': 'Bearer',
            'scope': 'identify guilds guilds.members.read',
            'access_token': 'temporary-access',
            'refresh_token': 'grant-two',
            'expires_in': 3600,
          }),
          _LocalResponse(200, {
            'id': verified ? _user : _server,
            'username': 'user-$_user',
          }),
          _LocalResponse(503, {}),
        ]);
        await HttpOverrides.runZoned(() async {
          final accounts = DiscordAccounts(
            canConnect: () => true,
            changed: () {},
            store: vault.open(),
          );
          final current = accounts.current;
          await current.resume(
            current.selection,
            accounts.saved.single,
            acceptedRisk: true,
          );
          expect(current.directory, isNull);
          expect(
            current.error,
            verified
                ? DiscordSignInError.unavailable
                : DiscordSignInError.invalid,
          );
          accounts.dispose();
        }, createHttpClient: (_) => http);
        expect(http.requests.map((r) => r.uri.path), [
          '/api/oauth2/token',
          '/api/v10/users/@me',
          if (verified) '/api/v10/users/@me/guilds',
        ]);
        expect(
          http.requests.every(
            (r) => !r.followRedirects && r.uri.origin == 'https://discord.com',
          ),
          isTrue,
        );
        final first = http.requests.first;
        expect(first.method, 'POST');
        expect(
          first.headers.fields.containsKey(HttpHeaders.authorizationHeader),
          isFalse,
        );
        expect(Uri.splitQueryString(utf8.decode(first.body.takeBytes())), {
          'client_id': _app,
          'grant_type': 'refresh_token',
          'refresh_token': 'grant-one',
        });
        for (final req in http.requests.skip(1)) {
          expect(req.method, 'GET');
          expect(
            req.headers.fields[HttpHeaders.authorizationHeader],
            'Bearer temporary-access',
          );
        }
        expect(
          vault.data,
          _stored(_user, rotation: verified ? 'grant-two' : 'grant-one'),
        );
      }
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'closing a session keeps the login and offline list until explicit sign-out',
    () async {
      final original = _stored(_user);
      ((original['accounts'] as List).single as Map)['offline'] = {
        'owner': _user,
        'savedAt': 1234567890000,
        'servers': [
          {'id': _server, 'name': 'Oak'},
        ],
      };
      final vault = _Vault()..data = original;
      final data = DiscordDirectory.fromResponses({
        'id': _user,
        'username': 'user-$_user',
        'avatar': '0123456789abcdef0123456789abcdef',
      }, []);
      final first = _Resuming(_user)..login.complete(data);
      final second = _Resuming(_user)..login.complete(data);
      final clients = [first, second];
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => clients.removeAt(0),
        store: vault.open(),
      );
      final account = accounts.current;
      final saved = accounts.saved.single;
      await account.resume(account.selection, saved, acceptedRisk: true);
      expect(account.storedLogin, same(saved));
      final owner = account.selection;
      account.closeSession(Object(), saved);
      account.closeSession(owner, _Resuming(_user).checkpointValue);
      final pending = account.refresh(data);
      account.closeSession(owner, saved);
      expect(first.closed, isFalse);
      first.update.complete(data);
      await pending;
      final request = account.picture(owner, data);
      account.closeSession(owner, saved);
      expect(first.closed, isTrue);
      expect(account.directory, isNull);
      expect(account.incarnation, isNull);
      expect(accounts.signedIn, isFalse);
      expect(account.storedLogin, isNull);
      expect(accounts.saved.single, same(saved));
      if (DiscordDirectory.features.offline) {
        expect(saved.openServers()!.servers.single.name, 'Oak');
      }
      if (DiscordDirectory.features.pictures) {
        expect(await request!.load(), isNull);
      }
      expect(vault.data, same(original));
      expect(vault.writes, 0);
      await account.resume(account.selection, saved, acceptedRisk: false);
      expect(second.resumed, isNull);
      await account.resume(account.selection, saved, acceptedRisk: true);
      account.closeSession(owner, saved);
      await account.disconnect(owner);
      expect(account.directory, same(data));
      await account.disconnect(account.selection);
      expect(second.closed, isTrue);
      expect(vault.data, isNull);
      expect(vault.writes, 1);
      accounts.dispose();
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'temporary login cannot alter a previous saved grant by closing',
    () async {
      final vault = _Vault()..data = _stored(_user);
      final initial = _Resuming(_user)..login.complete(_userDirectory(_user));
      final account = DiscordAccount(
        canConnect: () => true,
        changed: () {},
        connection: () => initial,
        store: vault.open(),
      );
      await _signIn(account);
      expect(account.savedLogin, isNull);
      final previous = account.storedLogin!;
      final next = _stored(_user, rotation: 'another-grant');
      vault.data = next;
      account.closeSession(account.selection, previous);
      expect(account.directory, isNotNull);
      account.closeSession(account.selection, account.storedLogin!);
      expect(initial.closed, isTrue);
      expect(vault.data, same(next));
      expect(vault.writes, 0);
      account.dispose();
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  test(
    'opt-in restart requires explicit selection and replaces only the verified grant',
    () async {
      final vault = _Vault();
      var online = true;
      final initial = _Resuming(_user, links: true);
      final first = DiscordAccounts(
        canConnect: () => online,
        changed: () {},
        connection: () => initial,
        store: vault.open(),
      );
      initial.login.complete(_userDirectory(_user));
      await _signIn(first.current, includeConnections: true, remember: true);
      expect(vault.data, _stored(_user, links: true));
      expect(first.current.remembered, isTrue);
      expect(first.saved, isEmpty);
      first.dispose();
      expect(initial.closed, isTrue);
      final second = _Resuming(_user, rotation: 'grant-two', links: true);
      final reopened = DiscordAccounts(
        canConnect: () => online,
        changed: () {},
        connection: () => second,
        store: vault.open(),
      );
      final account = reopened.current;
      final saved = reopened.saved.single;
      expect(saved.username, 'user-$_user');
      expect(second.resumed, isNull);
      await account.resume(account.selection, saved, acceptedRisk: false);
      online = false;
      await account.resume(account.selection, saved, acceptedRisk: true);
      online = true;
      await account.resume(Object(), saved, acceptedRisk: true);
      expect(second.resumed, isNull);
      second.login.complete(_userDirectory(_user));
      await account.resume(account.selection, saved, acceptedRisk: true);
      expect(second.resumed, same(saved));
      expect(account.canReadConnections, isTrue);
      expect(vault.data, _stored(_user, rotation: 'grant-two', links: true));
      second.update.complete(_userDirectory(_user));
      await account.refresh(account.directory!);
      expect(vault.writes, 2);
      await account.disconnect(account.selection);
      expect(vault.data, isNull);
      expect(second.closed, isTrue);
      reopened.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'profile retirement during persistence cannot populate another vault',
    () async {
      final vault = _Vault()..hold = Completer<void>();
      final initial = _Resuming(_user);
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => initial,
        store: vault.open(),
      );
      initial.login.complete(_userDirectory(_user));
      final pending = _signIn(accounts.current, remember: true);
      await Future<void>.delayed(Duration.zero);
      expect(accounts.current.committing, isTrue);
      accounts.retire();
      vault.data = _stored(_server);
      vault.hold!.complete();
      await pending;
      expect(vault.writes, 0);
      expect(accounts.saved.single.userId, _server);
      expect(accounts.current.directory, isNull);
      expect(accounts.current.error, isNull);
      accounts.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'a saved login can never change person or OAuth application on resume',
    () async {
      for (final wrongPerson in [true, false]) {
        final vault = _Vault()..data = _stored(_user);
        final client = _Resuming(
          wrongPerson ? _server : _user,
          client: wrongPerson ? _app : _server,
        );
        final accounts = DiscordAccounts(
          canConnect: () => true,
          changed: () {},
          connection: () => client,
          store: vault.open(),
        );
        final current = accounts.current;
        client.login.complete(_userDirectory(wrongPerson ? _server : _user));
        await current.resume(
          current.selection,
          accounts.saved.single,
          acceptedRisk: true,
        );
        expect(client.closed, isTrue);
        expect(current.directory, isNull);
        expect(
          current.error,
          wrongPerson ? DiscordSignInError.invalid : DiscordSignInError.storage,
        );
        expect(vault.writes, 0);
        expect(vault.data, _stored(_user));
        accounts.dispose();
      }
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'forget survives failed storage, then removes only the reviewed login',
    () async {
      final vault = _Vault();
      final clients = [_Resuming(_user), _Resuming(_server), _Resuming(_app)];
      var index = 0;
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => clients[index++],
        store: vault.open(),
      );
      for (final id in [_user, _server, _app]) {
        clients[index].login.complete(_userDirectory(id));
        await _signIn(accounts.current, remember: id != _app);
        accounts.add(accounts.current.selection);
      }
      expect(vault.writes, 2);
      accounts.retire();
      expect(accounts.saved.map((s) => s.userId), [_server, _user]);
      final saved = accounts.saved.first;
      final active = accounts.current;
      vault.fail = true;
      await active.forget(active.selection, saved);
      expect(active.error, DiscordSignInError.storage);
      expect(accounts.saved, hasLength(2));
      vault.fail = false;
      await active.forget(active.selection, saved);
      expect(vault.data, _stored(_user));
      expect(active.error, isNull);
      await accounts.signOutAll(active.selection);
      expect(vault.data, isNull);
      accounts.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'damaged or unfamiliar sign-ins stay untouched',
    () async {
      final vault = _Vault()..data = {..._stored(_user), 'version': 2};
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        store: vault.open(),
      );
      expect(accounts.saved, isEmpty);
      expect(accounts.canRemember, isFalse);
      expect(accounts.savedDamaged, isTrue);
      await accounts.signOutAll(accounts.current.selection);
      expect(vault.writes, 0);
      expect(vault.data?['version'], 2);
      accounts.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'fast account changes preserve separate grants and retire old routes',
    () async {
      final clients = [_Connection(), _Connection()];
      var index = 0;
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => clients[index++],
      );
      final first = DiscordDirectory.fromResponses({
        'id': _user,
        'username': 'first',
      }, []);
      final second = DiscordDirectory.fromResponses({
        'id': _app,
        'username': 'second',
      }, []);
      final original = accounts.current;
      final a = _signIn(original, includeConnections: true);
      clients.first.login.complete(first);
      await a;
      final owner = original.incarnation!;
      accounts.add(owner);
      expect(original.canConnect(), isFalse);
      expect(accounts.signedIn, isTrue);
      expect(accounts.others.single, same(first));
      final other = accounts.current;
      final b = _signIn(other);
      accounts.select(other.selection, first);
      expect(accounts.current, same(other));
      clients.last.login.complete(second);
      await b;
      expect(accounts.current.canReadConnections, isFalse);
      expect(await original.connections(first), isNull);
      expect(clients.first.linkRequests, 0);
      final previous = other.selection;
      accounts.select(previous, first);
      expect(accounts.current, same(original));
      expect(accounts.current.incarnation, isNot(same(owner)));
      expect(accounts.current.canReadConnections, isTrue);
      expect(accounts.others.single, same(second));
      accounts.signOutAll(previous);
      original.disconnect(owner);
      accounts.select(owner, second);
      expect(accounts.current.directory, same(first));
      expect(clients.first.closed, isFalse);
      expect(clients.last.closed, isFalse);
      final pending = original.connections(first);
      expect(clients.first.linkRequests, 1);
      accounts.retire();
      clients.first.links.complete([]);
      expect(await pending, isNull);
      expect(accounts.signedIn, isFalse);
      expect(accounts.others, isEmpty);
      expect(clients.first.closed, isTrue);
      expect(clients.last.closed, isTrue);
      expect(original.canConnect(), isFalse);
      accounts.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'authorizing the same Discord user replaces the old grant without merging',
    () async {
      final clients = [_Connection(), _Connection(), _Connection()];
      var index = 0;
      final accounts = DiscordAccounts(
        canConnect: () => true,
        changed: () {},
        connection: () => clients[index++],
      );
      final first = DiscordDirectory.fromResponses({
        'id': _user,
        'username': 'first',
      }, []);
      final updated = DiscordDirectory.fromResponses({
        'id': _user,
        'username': 'renamed',
      }, []);
      final a = _signIn(accounts.current, includeConnections: true);
      clients.first.login.complete(first);
      await a;
      accounts.add(accounts.current.selection);
      final b = _signIn(accounts.current);
      clients[1].login.complete(updated);
      await b;
      expect(clients.first.closed, isTrue);
      expect(accounts.others, isEmpty);
      expect(accounts.current.directory, same(updated));
      expect(accounts.current.canReadConnections, isFalse);
      accounts.add(accounts.current.selection);
      final pending = _signIn(accounts.current);
      accounts.signOutAll(accounts.current.selection);
      clients.last.login.complete(first);
      await pending;
      expect(accounts.signedIn, isFalse);
      expect(accounts.current.directory, isNull);
      expect(accounts.others, isEmpty);
      expect(clients.every((client) => client.closed), isTrue);
      accounts.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'linked accounts require a separate scope and explicit request',
    () async {
      final extra = DiscordAuthorization(_app, includeConnections: true);
      expect(
        extra.url.queryParameters['scope']!.split(' '),
        contains('connections'),
      );
      final clients = [_Connection(), _Connection()];
      var index = 0;
      final account = DiscordAccount(
        canConnect: () => true,
        changed: () {},
        connection: () => clients[index++],
      );
      final directory = DiscordDirectory.fromResponses({
        'id': _user,
        'username': 'me',
      }, []);
      for (final client in clients) {
        final enabled = client == clients.last;
        final loading = _signIn(account, includeConnections: enabled);
        client.login.complete(directory);
        await loading;
        expect(client.requestedLinks, enabled);
        expect(account.canReadConnections, enabled);
        expect(client.linkRequests, 0);
        final result = account.connections(directory);
        expect(client.linkRequests, enabled ? 1 : 0);
        account.disconnect(account.selection);
        if (enabled) client.links.complete([]);
        expect(await result, isNull);
        expect(account.canReadConnections, isFalse);
      }
      account.dispose();
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'native linked account projection separates visibility and revocation',
    () {
      final row = {
        'id': 'same',
        'name': 'name',
        'type': 'steam',
        'friend_sync': true,
        'show_activity': false,
        'visibility': 1,
        'verified': true,
      };
      final result = DiscordLinkedAccount.fromResponse([
        row,
        {...row, 'type': 'github', 'revoked': true, 'visibility': 0},
      ], expected: _user);
      expect(result.first.provider, 'github');
      expect(result.first.revoked, isTrue);
      expect(result.first.verified, isFalse);
      expect(result.first.onProfile, isFalse);
      expect(result.last.verified, isTrue);
      expect(result.last.onProfile, isTrue);
      expect(result.first.friendSync, isNull);
      expect(result.first.showActivity, isNull);
      if (DiscordDirectory.features.sharing) {
        expect(result.last.friendSync, isTrue);
        expect(result.last.showActivity, isFalse);
      } else {
        expect(result.last.friendSync, isNull);
        expect(result.last.showActivity, isNull);
      }
      expect(result.last.matches('steam'), isTrue);
      final unknown = DiscordLinkedAccount.fromResponse([
        {...row, 'visibility': 7},
      ], expected: _user);
      if (DiscordDirectory.features.sharing) {
        expect(unknown.single.onProfile, isNull);
      } else {
        expect(unknown.single.onProfile, isFalse);
      }
      expect(
        () => DiscordLinkedAccount.fromResponse([row, row], expected: _user),
        throwsFormatException,
      );
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'the native grant requires the requested scopes and owns renewal',
    () {
      for (final linked in [false, true]) {
        final request = DiscordAuthorization(_app, includeConnections: linked);
        final scopes = request.url.queryParameters['scope']!;
        DiscordGrant admit(String scope) => DiscordGrant.fromMetadata(
          type: 'Bearer',
          scope: scope,
          seconds: 3600,
          includeConnections: linked,
        );
        final grant = admit(scopes.split(' ').reversed.join(' '));
        expect(grant.renewAfter, const Duration(seconds: 3570));
        expect(grant.connections, linked);
        for (final value in [
          'identify',
          '$scopes bot',
          '$scopes connections',
          '$scopes guilds',
        ]) {
          expect(() => admit(value), throwsFormatException);
        }
      }
      final limited = DiscordGrant.failure(
        status: 429,
        exchange: true,
        header: 2,
        body: 2.4,
      );
      expect(limited.error, DiscordSignInError.rateLimited.name);
      expect(limited.retryAfter, const Duration(seconds: 3));
      final expired = DiscordGrant.failure(status: 401, exchange: false);
      expect(expired.error, DiscordSignInError.expired.name);
      expect(expired.retryAfter, isNull);
    },
    skip: !DiscordDirectory.available,
  );

  test('channel consent is a separate one-shot PKCE grant or unavailable', () {
    final ordinary = DiscordAuthorization(_app);
    if (!DiscordDirectory.features.channelPosting) {
      expect(
        () => DiscordAuthorization.forChannel(_app),
        throwsA(DiscordSignInError.unavailable),
      );
      return;
    }
    final channel = DiscordAuthorization.forChannel(_app);
    final params = channel.url.queryParameters;
    expect(channel.url.origin, 'https://discord.com');
    expect(params['response_type'], 'code');
    expect(params['prompt'], 'consent');
    expect(params['scope'], 'identify webhook.incoming');
    expect(params['code_challenge_method'], 'S256');
    expect(
      params['code_challenge'],
      isNot(ordinary.url.queryParameters['code_challenge']),
    );
    expect(params.containsKey('code_verifier'), isFalse);
    expect(params.containsKey('client_secret'), isFalse);
    expect(params['redirect_uri'], DiscordAuthorization.callback.toString());
    final redirect = DiscordAuthorization.callback.replace(
      queryParameters: {
        'iss': 'https://discord.com',
        'state': params['state']!,
        'code': 'channel',
      },
    );
    expect(ordinary.receive(redirect), isNull);
    expect(channel.receive(redirect), 'channel');
    expect(channel.receive(redirect), isNull);
    expect(
      () => DiscordBrowserPolicy.parameters(
        application: _app,
        state: params['state']!,
        challenge: params['code_challenge']!,
        connections: true,
        channelPosting: true,
      ),
      throwsFormatException,
    );
  });

  test('OAuth uses a fresh S256 code challenge and only directory scopes', () {
    final first = DiscordAuthorization(_app);
    final second = DiscordAuthorization(_app);
    final url = first.url;
    expect(url.origin, 'https://discord.com');
    expect(url.path, '/oauth2/authorize');
    final q = url.queryParameters;
    expect(q['response_type'], 'code');
    expect(q['scope']!.split(' ').toSet(), {
      'identify',
      'guilds',
      'guilds.members.read',
    });
    expect(q['code_challenge_method'], 'S256');
    expect(q['state'], hasLength(43));
    expect(q['code_challenge'], hasLength(43));
    expect(q.containsKey('client_secret'), isFalse);
    expect(q.containsKey('code_verifier'), isFalse);
    expect(q['redirect_uri'], DiscordAuthorization.callback.toString());
    expect(q['state'], isNot(second.url.queryParameters['state']));
    expect(
      q['code_challenge'],
      isNot(second.url.queryParameters['code_challenge']),
    );
    for (final id in [
      'user token',
      '123',
      '18446744073709551616',
      '001234567890123456',
    ]) {
      expect(validDiscordApplicationId(id), isFalse);
    }
  });

  test('unrelated redirects cannot complete a login or take its state', () {
    final flow = DiscordAuthorization(_app);
    final state = flow.url.queryParameters['state']!;
    final uri = DiscordAuthorization.callback.replace(
      queryParameters: {
        'iss': 'https://discord.com',
        'state': state,
        'code': 'approved',
      },
    );
    for (final invalid in [
      uri.replace(host: 'localhost'),
      uri.replace(port: 1),
      uri.replace(path: '/wrong'),
      uri.replace(fragment: 'anything'),
      uri.replace(query: '${uri.query}&code=extra'),
      uri.replace(query: '${uri.query}&error=denied'),
      uri.replace(query: '${uri.query}&access_token=unexpected'),
      uri.replace(query: '${uri.query}&token_type=unexpected'),
      uri.replace(
        queryParameters: {...uri.queryParameters, 'code': 'bad code'},
      ),
      uri.replace(
        queryParameters: {...uri.queryParameters, 'code': 'a' * 2049},
      ),
      uri.replace(queryParameters: {...uri.queryParameters, 'state': 'stale'}),
      uri.replace(
        queryParameters: {
          ...uri.queryParameters,
          'iss': 'https://example.test',
        },
      ),
      Uri(path: '/conest/discord', query: uri.query),
    ]) {
      expect(flow.receive(invalid), isNull);
    }
    expect(flow.receive(uri), 'approved');
    expect(flow.receive(uri), isNull);
  });

  test('only an unambiguous denial completes a requested login', () {
    final flow = DiscordAuthorization(_app);
    final denial = DiscordAuthorization.callback.replace(
      queryParameters: {
        'state': flow.url.queryParameters['state']!,
        'iss': 'https://discord.com',
        'error': 'access_denied',
      },
    );
    expect(
      flow.receive(denial.replace(query: '${denial.query}&error=duplicate')),
      isNull,
    );
    expect(
      () => flow.receive(denial),
      throwsA(equals(DiscordSignInError.denied)),
    );
    expect(flow.receive(denial), isNull);
  });

  test('consent, owner and connectivity gate OAuth independently', () async {
    var online = false;
    final client = _Connection();
    final account = DiscordAccount(
      canConnect: () => online,
      changed: () {},
      connection: () => client,
    );
    final before = account.selection;
    await _signIn(account);
    online = true;
    await _signIn(account, accepted: false);
    account.retire();
    await _signIn(account, owner: before);
    expect(client.attempts, 0);
    final loading = _signIn(account);
    expect(account.busy, isTrue);
    expect(client.attempts, 1);
    account.disconnect(account.selection);
    client.login.completeError(StateError('private contents'));
    await loading;
    expect(client.closed, isTrue);
    expect(account.error, isNull);
    expect(account.busy, isFalse);
    expect(account.incarnation, isNull);
    account.dispose();
  });

  test('network failure is shown without provider or callback text', () async {
    final client = _Connection();
    final account = DiscordAccount(
      canConnect: () => true,
      changed: () {},
      connection: () => client,
    );
    final loading = _signIn(account);
    client.login.completeError(StateError('sensitive callback'));
    await loading;
    expect(account.error, DiscordSignInError.unavailable);
    expect(client.closed, isTrue);
    expect(account.busy, isFalse);
    account.dispose();
  });

  test(
    'profile shows only active server tags and public badges',
    () {
      final tag = {
        'identity_guild_id': _server,
        'identity_enabled': true,
        'tag': 'ME',
      };
      final user = {
        'id': '4194304',
        'username': 'me',
        'flags': 1,
        'public_flags': 64,
        'locale': 'en-GB',
        'accent_color': 0xab1212,
        'primary_guild': tag,
      };
      final guilds = [
        {'id': _server, 'name': 'Tagged', 'owner': false, 'permissions': '0'},
      ];
      final directory = DiscordDirectory.fromResponses(user, guilds);
      expect(directory.created, DateTime.utc(2015, 1, 1, 0, 0, 0, 1));
      expect(directory.badges, [DiscordBadge.bravery]);
      if (DiscordDirectory.features.appearance) {
        expect(directory.accent, 0xab1212);
        expect(directory.locale, 'en-GB');
      } else {
        expect(directory.accent, isNull);
        expect(directory.locale, isNull);
      }
      expect(directory.taggedGuild, same(directory.guilds.single));
      expect(directory.tag, 'ME');
      expect(DiscordDirectory.fromResponses(user, []).taggedGuild, isNull);
      for (final enabled in [null, false]) {
        final updated = DiscordDirectory.fromResponses({
          ...user,
          'primary_guild': {...tag, 'identity_enabled': enabled},
        }, guilds);
        expect(updated.tag, isNull);
        expect(updated.taggedGuild, isNull);
      }
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'member restrictions and onboarding are scoped to the current user',
    () {
      DiscordMembership view(String user) => DiscordMembership.fromResponse(
        {
          'user': {'id': user, 'flags': 1 << 10},
          'roles': [],
          'mute': true,
          'deaf': 1,
          'flags': (1 << 4) | (1 << 7) | (1 << 1) | (1 << 3) | (1 << 5),
        },
        expected: _user,
        guildId: _server,
      );
      final me = view(_user);
      expect(me.ownerId, _user);
      expect(me.guildId, _server);
      if (DiscordDirectory.features.membershipStatus) {
        expect(me.status, [
          DiscordMemberStatus.voiceGuest,
          DiscordMemberStatus.nameBlocked,
          DiscordMemberStatus.muted,
          DiscordMemberStatus.onboarded,
          DiscordMemberStatus.guideStarted,
        ]);
      } else {
        expect(me.status, isEmpty);
      }
      expect(() => view(_server), throwsFormatException);
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'server privileges and timeouts follow the selected Discord account',
    () {
      final current = DiscordDirectory.fromResponses(
        {'id': _user, 'username': 'person'},
        [
          {
            'id': _server,
            'name': 'Staff',
            'owner': false,
            'permissions': '1099511627778',
          },
          {'id': '55', 'name': 'Admin', 'owner': false, 'permissions': '8'},
        ],
      );
      final member = DiscordMembership.fromResponse(
        {
          'user': {'id': _user},
          'roles': [],
          'communication_disabled_until': '2030-01-03T08:30:00+02:00',
        },
        expected: _user,
        guildId: _server,
      );
      if (DiscordDirectory.features.privileges) {
        expect(
          current.guilds.first.privileges,
          hasLength(DiscordPrivilege.values.length),
        );
        expect(current.guilds.last.privileges, {
          DiscordPrivilege.timeoutMembers,
          DiscordPrivilege.kickMembers,
        });
        expect(member.timeoutUntil, DateTime.utc(2030, 1, 3, 6, 30));
      } else {
        expect(current.guilds.last.privileges, isEmpty);
        expect(member.timeoutUntil, isNull);
      }
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'native directory owns account binding, guild order and roles',
    () {
      final user = {
        'id': _user,
        'username': 'handle',
        'global_name': 'Display',
      };
      final guild = {
        'id': _server,
        'name': 'Zeta',
        'owner': false,
        'permissions': '40',
        'approximate_member_count': 27,
        'features': ['VERIFIED'],
      };
      final other = {
        ...guild,
        'id': '100000000000000004',
        'owner': true,
        'name': 'alpha',
      };
      final value = DiscordDirectory.fromResponses(user, [
        guild,
        other,
      ], expected: _user);
      expect(value.displayName, 'Display');
      expect(value.guilds.first.name, 'alpha');
      expect(value.guilds.first.role, DiscordRole.owner);
      expect(value.guilds.last.role, DiscordRole.administrator);
      expect(value.guilds.last.verified, isTrue);
      expect(value.guilds.last.members, 27);
      expect(value.guilds.last.matches('zet'), isTrue);
      expect(
        () => DiscordDirectory.fromResponses(user, [guild, guild]),
        throwsFormatException,
      );
      expect(
        () => DiscordDirectory.fromResponses(user, [guild], expected: _app),
        throwsFormatException,
      );
      expect(
        () => DiscordDirectory.fromResponses({...user, 'bot': true}, []),
        throwsFormatException,
      );
      expect(
        () => DiscordMembership.fromResponse(
          {
            'user': {'id': _app},
            'roles': [],
          },
          expected: _user,
          guildId: _server,
        ),
        throwsFormatException,
      );
    },
    skip: !DiscordDirectory.available,
  );

  test(
    'late membership and account replacement cannot cross sign-ins',
    () async {
      final clients = [_Connection(), _Connection()];
      var index = 0;
      final account = DiscordAccount(
        canConnect: () => true,
        changed: () {},
        connection: () => clients[index++],
      );
      final user = DiscordDirectory.fromResponses(
        {'id': _user, 'username': 'first'},
        [
          {'id': _server, 'name': 'server', 'owner': true, 'permissions': '0'},
        ],
      );
      final other = DiscordDirectory.fromResponses({
        'id': _app,
        'username': 'second',
      }, []);
      final loading = _signIn(account);
      clients.first.login.complete(user);
      await loading;
      final owner = account.incarnation!;
      final pending = account.membership(user, user.guilds.single);
      expect(clients.first.loads, 1);
      account.disconnect(owner);
      final second = _signIn(account);
      clients.last.login.complete(other);
      await second;
      clients.first.details.complete(
        DiscordMembership.fromResponse(
          {'roles': []},
          expected: _user,
          guildId: _server,
        ),
      );
      expect(await pending, isNull);
      account.disconnect(owner);
      expect(account.directory, same(other));
      expect(await account.membership(user, user.guilds.single), isNull);
      expect(clients.last.loads, 0);
      final update = account.refresh(other);
      clients.last.update.complete(user);
      await update;
      expect(account.directory, isNull);
      expect(account.error, DiscordSignInError.invalid);
      expect(clients.last.closed, isTrue);
      account.dispose();
    },
    skip: !DiscordDirectory.available,
  );
}

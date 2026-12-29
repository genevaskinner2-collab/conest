import 'dart:async';

import 'package:conest/src/discord/discord_account.dart';
import 'package:conest/src/discord/discord_directory.dart';
import 'package:conest/src/discord/discord_oauth.dart';
import 'package:flutter_test/flutter_test.dart';

const _app = '100000000000000001';
const _user = '100000000000000002';
const _server = '100000000000000003';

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

Future<void> _signIn(
  DiscordAccount account, {
  Object? owner,
  bool accepted = true,
  bool includeConnections = false,
}) => account.connect(
  clientId: _app,
  owner: owner ?? account.selection,
  acceptedRisk: accepted,
  includeConnections: includeConnections,
  open: (_) async => throw StateError('Unexpected browser launch'),
);

void main() {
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
      expect(
        () => DiscordLinkedAccount.fromResponse([row, row], expected: _user),
        throwsFormatException,
      );
    },
    skip: !DiscordDirectory.available,
  );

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

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:conest/src/matrix_account_policy.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/native_library.dart';
import 'package:flutter_test/flutter_test.dart';

MatrixAccountPolicy? _nativePolicy() {
  for (final path in conestNativeLibraryCandidates()) {
    try {
      return MatrixAccountPolicy.load(DynamicLibrary.open(path));
    } on ArgumentError {
      continue;
    }
  }
  return null;
}

Map<String, dynamic> _device(int id) => {
  'userId': '@user$id:example.test',
  'deviceId': 'PHONE$id',
  'accessToken': 'fixture$id',
  'refreshToken': 'refresh$id',
  'homeserver': 'https://example.test/',
  'store': 's${id.toRadixString(16).padLeft(32, "0")}',
};

Map<String, dynamic> _records(List<Map<String, dynamic>> entries) => {
  'version': 1,
  'accounts': entries,
};

class _Api implements MatrixNativeApi, MatrixAccountApi {
  _Api(this.accountPolicy);
  @override
  final MatrixAccountPolicy? accountPolicy;
  final stream = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final commands = <(String, Map<String, Object?>)>[];
  Iterable<String> get ops => commands.map((e) => e.$1);
  Map<String, Object?> last(String op) =>
      commands.lastWhere((e) => e.$1 == op).$2;
  Map<String, dynamic>? live;
  Map<String, dynamic>? restored;
  Map<String, dynamic>? suspended;
  Completer<void>? wait;
  Map<String, dynamic> next = _device(2);

  @override
  Stream<Map<String, dynamic>> get events => stream.stream;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    commands.add((op, parameters));
    switch (op) {
      case 'restore':
        return live = restored ?? parameters['session'] as Map<String, dynamic>;
      case 'login_password':
        return live = next;
      case 'suspend_account':
        await wait?.future;
        final row = live!;
        live = null;
        return suspended ?? row;
      case 'logout':
      case 'forget':
        live = null;
      case 'start_sync':
        return {'notifications': 1, 'directHandoffs': 1};
      case 'rooms':
        return {'rooms': []};
    }
    return {};
  }
}

class _Vault {
  _Vault(MatrixAccountPolicy? policy) : api = _Api(policy) {
    client = MatrixClientService(
      api: api,
      store: () async => (path: 'vault.matrix', passphrase: 'fixture'),
      onSession: (session) async {
        mainWrites++;
        main = session;
      },
      onToDevice: received.add,
      readPrimary: () => main,
      readAccounts: () => records,
      writeAccounts: (value, current) async {
        await hold?.future;
        if (fail || !current()) throw StateError('unavailable');
        records = value;
        writes++;
      },
      canSwitchAccounts: () => standalone,
    );
    addTearDown(api.stream.close);
    addTearDown(client.dispose);
  }

  final _Api api;
  late final MatrixClientService client;
  final received = <Map<String, dynamic>>[];
  Map<String, dynamic>? main = _device(1);
  Map<String, dynamic>? records;
  int mainWrites = 0, writes = 0;
  bool standalone = true, fail = false;
  Completer<void>? hold;
  Future<void> start() => client.restore(main!);
  Future<void> login() => client.signInWithPassword(
    homeserver: 'https://example.test/',
    user: 'user2',
    password: 'fixture',
  );
  Future<void> add() async {
    await client.addPersonalAccount(client.selectionOwner!);
    await login();
  }
}

void main() {
  final policy = _nativePolicy();
  test(
    'legacy Matrix only opens main and keeps parked accounts intact',
    () async {
      final v = _Vault(null)..records = _records([_device(2)]);
      final client = v.client;
      await v.start();
      expect(client.supportsAccounts, isFalse);
      expect(client.selectionOwner, isNull);
      expect(client.hasInactiveAccounts, isTrue);
      expect(client.personalAccounts, isEmpty);
      await client.addPersonalAccount(Object());
      expect(client.userId, v.main!['userId']);
      expect(v.api.ops, ['restore', 'start_sync', 'rooms']);
      await client.signOut();
      expect(v.writes, 0);
      expect(v.records, _records([_device(2)]));
    },
  );
  group('Standalone Matrix accounts', () {
    test(
      'add, park and reopen never select another account as a carrier',
      () async {
        final v = _Vault(policy);
        final client = v.client;
        await v.start();
        final main = v.main;
        final token = client.selectionOwner!;
        final first = client.sessionIncarnation;
        await client.addPersonalAccount(token);
        expect(client.personalLoginPending, isTrue);
        expect(client.signedIn, isFalse);
        expect(
          v.api.last('suspend_account').keys,
          unorderedEquals(['userId', 'deviceId', 'store', 'homeserver']),
        );
        expect(v.main, same(main));
        await expectLater(client.restore(main!), throwsStateError);
        await expectLater(
          client.signInWithPassword(
            homeserver: 'https://example.test/',
            user: 'x',
            password: 'x',
            deviceId: 'PHONE1',
          ),
          throwsStateError,
        );
        await v.login();
        final row = client.personalAccounts.single;
        expect(client.personalMatrixAccount, isTrue);
        expect(client.activePersonalLogin, same(row));
        expect(
          v.api.last('login_password')['storePath'],
          'vault.matrix-personal',
        );
        expect(v.api.last('login_password').containsKey('deviceId'), isFalse);
        expect(v.mainWrites, 1);
        expect(v.records, _records([_device(2)]));
        expect(
          client.sessionIncarnationFor(
            row.userId,
            row.deviceId,
            Uri.parse(row.homeserver),
          ),
          isNull,
        );
        const event = {
          'type': 'to_device',
          'event': <String, dynamic>{'sender': '@example:example.test'},
        };
        v.api.stream.add(event);
        await expectLater(
          client.sendToDevice(
            type: 'event',
            userId: 'other',
            deviceId: '*',
            content: {},
          ),
          throwsStateError,
        );
        await expectLater(
          client.prepareDirectHandoff('@user4:example.test'),
          throwsStateError,
        );
        expect(v.api.ops, isNot(contains('prepare_direct')));
        expect(v.received, isEmpty);
        final alternate = client.session!;
        await client.leavePersonalAccount();
        expect(client.personalMatrixAccount, isFalse);
        expect(client.userId, '@user1:example.test');
        expect(client.sessionIncarnation, isNot(same(first)));
        expect(v.api.last('restore')['storePath'], 'vault.matrix');
        v.api.stream.add(event);
        expect(v.received, hasLength(1));
        await expectLater(client.restore(alternate), throwsStateError);
        await client.addPersonalAccount(token);
        expect(client.personalMatrixAccount, isFalse);
        await client.resumePersonalAccount(client.selectionOwner!, row);
        expect(client.userId, row.userId);
        expect(v.api.last('restore')['storePath'], 'vault.matrix-personal');
        expect(v.api.ops, isNot(contains('logout')));
        expect(v.api.ops, isNot(contains('forget')));
        expect(v.api.ops, isNot(contains('send_to_device')));
        expect(v.writes, 1);
      },
    );

    test(
      'restart waits for selection and resumes only that saved device',
      () async {
        final first = _Vault(policy);
        await first.add();
        final v = _Vault(policy)
          ..records =
              jsonDecode(jsonEncode(first.records)) as Map<String, dynamic>;
        final client = v.client;
        expect(client.personalAccounts.single.userId, '@user2:example.test');
        expect(v.api.ops, isEmpty);
        await v.start();
        expect(v.api.ops, ['restore', 'start_sync', 'rooms']);
        expect(client.personalMatrixAccount, isFalse);
        final stale = client.selectionOwner!;
        v.standalone = false;
        await client.resumePersonalAccount(
          stale,
          client.personalAccounts.first,
        );
        expect(client.userId, '@user1:example.test');
        v.standalone = true;
        await client.resumePersonalAccount(
          client.selectionOwner!,
          client.personalAccounts.first,
        );
        expect(client.userId, '@user2:example.test');
        expect(v.writes, 0);
      },
    );

    test(
      'suspension waits for rotation and refuses other interactions',
      () async {
        final v = _Vault(policy);
        final client = v.client;
        await v.add();
        final hold = v.api.wait = Completer<void>();
        v.api.suspended = {
          ..._device(2),
          'accessToken': 'latest',
          'refreshToken': 'renewed',
        };
        final switching = client.leavePersonalAccount();
        expect(client.switchingAccount, isTrue);
        expect(client.sessionIncarnation, isNull);
        expect(client.selectionOwner, isNull);
        await expectLater(client.leavePersonalAccount(), throwsStateError);
        await expectLater(client.signOut(), throwsStateError);
        await expectLater(v.login(), throwsStateError);
        await expectLater(v.start(), throwsStateError);
        client.supersedePendingSignIn();
        hold.complete();
        await switching;
        expect(v.records, _records([v.api.suspended!]));
        expect(client.userId, '@user1:example.test');
        expect(v.mainWrites, 1);
      },
    );

    test(
      'failed checkpoint preserves parked sessions and retries latest grant',
      () async {
        final v = _Vault(policy)..records = _records([_device(3)]);
        await v.add();
        final prior = v.records;
        v.api.suspended = {..._device(2), 'accessToken': 'latest'};
        v.fail = true;
        await expectLater(v.client.leavePersonalAccount(), throwsStateError);
        expect(v.client.personalMatrixAccount, isTrue);
        expect(v.records, same(prior));
        expect(v.mainWrites, 0);
        expect(v.api.ops, isNot(contains('restore')));
        v.fail = false;
        await v.client.leavePersonalAccount();
        expect(v.records, _records([_device(3), v.api.suspended!]));
        expect(v.api.ops.where((op) => op == 'suspend_account'), hasLength(1));
      },
    );

    test(
      'stale vault write cannot replace or remove other parked entries',
      () async {
        final v = _Vault(policy)..records = _records([_device(3)]);
        await v.client.addPersonalAccount(v.client.selectionOwner!);
        final gate = v.hold = Completer<void>();
        final login = v.login();
        await Future<void>.delayed(Duration.zero);
        final replacement = v.records = _records([_device(4)]);
        gate.complete();
        await expectLater(login, throwsStateError);
        await expectLater(v.client.leavePersonalAccount(), throwsStateError);
        expect(v.records, same(replacement));
        expect(v.api.ops, isNot(contains('start_sync')));
        expect(v.mainWrites, 0);
        expect(v.writes, 0);
      },
    );

    test(
      'a duplicate device cannot be used to log out the main account',
      () async {
        final v = _Vault(policy)..records = _records([_device(3)]);
        v.api.next = _device(1);
        await expectLater(v.add(), throwsA(isA<FormatException>()));
        expect(v.client.signedIn, isFalse);
        expect(v.client.session, isNull);
        await v.client.signOut();
        expect(v.api.ops, ['login_password']);
        await v.client.leavePersonalAccount();
        expect(v.client.userId, '@user1:example.test');
        expect(v.records, _records([_device(3)]));
        expect(v.writes, 0);
      },
    );

    for (final op in ['logout', 'forget', 'revoked']) {
      test('$op removes only the chosen account', () async {
        final v = _Vault(policy)..records = _records([_device(3), _device(2)]);
        final client = v.client;
        final sibling = client.personalAccounts.first;
        final prior = v.main;
        await client.resumePersonalAccount(
          client.selectionOwner!,
          client.personalAccounts.last,
        );
        if (op == 'revoked') {
          v.api.stream.add({'type': 'session_revoked'});
          await Future<void>.delayed(Duration.zero);
        } else {
          await client.signOut(force: op == 'forget');
        }
        expect(v.main, same(prior));
        expect(v.mainWrites, 0);
        expect(v.records, _records([_device(3)]));
        expect(client.activePersonalLogin, isNull);
        expect(client.personalMatrixAccount, isTrue);
        expect(
          v.api.last(op == 'revoked' ? 'forget' : op)['storePath'],
          'vault.matrix-personal',
        );
        await client.resumePersonalAccount(client.selectionOwner!, sibling);
        expect(client.userId, '@user3:example.test');
        await client.signOut(force: true);
        expect(v.records, isNull);
      });
    }

    test(
      'foreign native restore never installs or overwrites the selected device',
      () async {
        final v = _Vault(policy)..records = _records([_device(3), _device(2)]);
        final client = v.client;
        final prior = v.records;
        v.api.restored = _device(3);
        await expectLater(
          client.resumePersonalAccount(
            client.selectionOwner!,
            client.personalAccounts.last,
          ),
          throwsStateError,
        );
        expect(client.sessionIncarnation, isNull);
        expect(v.api.ops, ['restore']);
        expect(v.records, same(prior));
        expect(v.mainWrites, 0);
        v.api.restored = null;
        await client.resumePersonalAccount(
          client.selectionOwner!,
          client.personalAccounts.last,
        );
        expect(client.userId, '@user2:example.test');
      },
    );

    test(
      'ambiguous and damaged records never reach the SDK or a writer',
      () async {
        final v = _Vault(policy);
        final client = v.client;
        for (final rows in [
          [_device(1)],
          [_device(2), _device(2)],
          [
            {..._device(2), 'store': '../other'},
          ],
          [
            {..._device(2), 'oauthClientId': 45},
          ],
          [
            {..._device(2), 'accessToken': null},
          ],
        ]) {
          final prior = v.records = _records(rows);
          expect(client.accountListDamaged, isTrue);
          expect(client.personalAccounts, isEmpty);
          await expectLater(
            client.addPersonalAccount(client.selectionOwner!),
            throwsStateError,
          );
          expect(v.records, same(prior));
        }
        expect(v.api.ops, isEmpty);
        expect(v.writes, 0);
      },
    );
  }, skip: policy == null);
}

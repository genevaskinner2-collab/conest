import 'dart:async';
import 'dart:io';

import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_bridge.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_content_access.dart';
import 'package:conest/src/telegram/telegram_forward.dart';
import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

const _testKeys = TelegramApiKeys(1, 'fake');

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true) {
    addChat(
      10,
      'Chat',
      unread: 2,
      messages: [
        for (final id in [1, 2, 3]) row(id),
      ],
    )['last_read_inbox_message_id'] = 1;
  }

  bool malformedActor = false;
  Object? actorId;
  bool refuseSubscription = false;
  bool refuseClose = false;
  bool refuseLogout = false;
  String? refuseStartup;
  Completer<void>? releaseStartup;
  Completer<void>? releaseClose;
  List<Map<String, dynamic>>? page;
  int closes = 0;
  int logoutRequests = 0;
  final logout = Completer<void>();
  final historyStarted = Completer<void>();
  final releaseHistory = Completer<void>();
  bool holdHistory = false;

  static Map<String, dynamic> row(int id) =>
      FakeTdEngine.message(id: id, chatId: 10, text: 'row$id');

  void incoming(int id) =>
      emit({'@type': 'updateNewMessage', 'message': row(id)});

  @override
  Stream<Map<String, dynamic>> get updates => refuseSubscription
      ? throw StateError('reader unavailable')
      : super.updates;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final type = request['@type'];
    if (type == 'setTdlibParameters' &&
        refuseStartup == 'checkDatabaseEncryptionKey') {
      emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateWaitEncryptionKey'},
      });
      return {'@type': 'ok'};
    }
    if (type == refuseStartup && releaseStartup == null) {
      throw const TdError(503, 'private startup detail');
    }
    if (type == 'logOut') {
      logoutRequests++;
      await logout.future;
      if (refuseLogout) throw const TdError(503, 'private detail');
    }
    final answer = await super.send(request, timeout: timeout);
    if (type == refuseStartup) {
      await releaseStartup!.future;
      throw const TdError(503, 'late startup detail');
    }
    if (type == 'getMe' && malformedActor) {
      return {...answer, '@type': 'chat'};
    }
    if (type == 'getMe' && actorId != null) {
      return {...answer, 'id': actorId};
    }
    if (type == 'getChatHistory' && holdHistory) {
      historyStarted.complete();
      await releaseHistory.future;
    }
    if (type == 'getChatHistory' && page != null) {
      return {...answer, 'messages': page};
    }
    return answer;
  }

  @override
  Future<void> close() async {
    closes++;
    if (refuseClose) throw StateError('database still open');
    if (releaseClose != null) await releaseClose!.future;
    await super.close();
  }
}

class _DroppedReader extends _Engine {
  @override
  Stream<Map<String, dynamic>> get updates => super.updates.transform(
    StreamTransformer.fromHandlers(
      handleData: (update, sink) {
        switch (update['@type']) {
          case 'readerError':
            sink.addError(const TdError(0, 'private reader detail'));
          case 'readerDone':
            sink.close();
          default:
            sink.add(update);
        }
      },
    ),
  );
}

Future<void> _until(ChangeNotifier source, bool Function() condition) async {
  if (condition()) return;
  final signal = Completer<void>();
  void changed() {
    if (condition() && !signal.isCompleted) signal.complete();
  }

  source.addListener(changed);
  try {
    await signal.future.timeout(const Duration(seconds: 3));
  } finally {
    source.removeListener(changed);
  }
}

void main() {
  late Directory root;
  late Object profile;
  late Map<String, Object?>? account;
  late List<_Engine> engines;
  late List<Map<String, Object?>> batches;
  late TelegramService service;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('tg-offline-');
    profile = Object();
    account = {'enabled': true, 'dbKey': 'fixture'};
    engines = [];
    batches = [];
    addTearDown(() => root.delete(recursive: true));
  });

  TelegramService make({
    Future<Directory> Function()? directory,
    Future<void> Function(Map<String, Object?>?)? write,
    _Engine Function()? engine,
    bool Function()? probe,
    bool Function()? canBridge,
    void Function(String)? log,
  }) {
    final created = TelegramService(
      keys: _testKeys,
      probe: probe,
      canBridge: canBridge,
      log: log,
      engineFactory: () {
        engines.add(engine?.call() ?? _Engine());
        return engines.last;
      },
      directory: directory ?? () async => root,
      readAccount: () => account,
      writeAccount: write ?? (next) async => account = next,
      readMods: () => null,
      writeMods: (_) {},
      bridgeOwner: () => profile,
      readBridge: () => {
        'chats': [10],
      },
      bridgeOut: batches.add,
    );
    return service = created;
  }

  Future<TelegramClient> ready() async {
    await service.start();
    await _until(service, () => service.client?.chats.containsKey(10) == true);
    return service.client!;
  }

  List<String> sent() => [
    for (final batch in batches)
      for (final item in batch['items'] as List)
        (item as Map)['text'] as String,
  ];

  for (final remove in [false, true]) {
    test(
      'M30 concurrent enable keeps one database key, remove=$remove',
      () async {
        account = null;
        final writing = Completer<void>();
        final release = Completer<void>();
        final writes = <Map<String, Object?>?>[];
        make(
          write: (next) async {
            writes.add(next);
            if (!writing.isCompleted) writing.complete();
            await release.future;
            account = next;
          },
        );
        addTearDown(service.dispose);
        final first = service.enable();
        await writing.future;
        final second = remove ? service.disable() : service.enable();
        await Future<void>.delayed(Duration.zero);
        expect(writes, hasLength(1));
        release.complete();
        await Future.wait([first, second]);
        if (remove) {
          expect(account, isNull);
          expect(service.client, isNull);
          expect(
            engines.every((engine) => engine.setParameters == null),
            isTrue,
          );
        } else {
          await ready();
          expect(writes, hasLength(1));
          expect(
            engines.single.setParameters!['database_encryption_key'],
            account!['dbKey'],
          );
        }
      },
    );
  }

  test('M30 a missing package leaves an enabled database dormant', () async {
    var probes = 0;
    make(
      probe: () {
        probes++;
        return false;
      },
    );
    addTearDown(service.dispose);
    await service.start();
    expect(service.supported, isFalse);
    expect(service.client, isNull);
    expect(service.enabled, isTrue);
    expect(probes, 1);
    expect(engines, isEmpty);
    expect(account?['dbKey'], 'fixture');
  });

  for (final step in [
    'getOption',
    'setTdlibParameters',
    'checkDatabaseEncryptionKey',
  ]) {
    test('M30 retry after $step failure waits for database close', () async {
      final old = _Engine()
        ..refuseStartup = step
        ..releaseClose = Completer<void>();
      final logs = <String>[];
      make(engine: () => engines.isEmpty ? old : _Engine(), log: logs.add);
      addTearDown(service.dispose);
      await service.start();
      await _until(service, () => service.client?.auth == TgAuth.closed);
      expect(service.client!.authError, isNull);
      expect(service.client!.bridgeLogin, isNull);
      expect(logs.single, contains('TdError'));
      expect(logs.single, isNot(contains('private')));
      expect(service.enabled, isTrue);
      final retry = Future.wait([service.start(), service.start()]);
      await Future<void>.delayed(Duration.zero);
      expect(engines, hasLength(1));
      expect(old.closes, 1);
      expect(account?['dbKey'], 'fixture');
      old.releaseClose!.complete();
      await retry;
      await _until(service, () => service.client?.bridgeLogin != null);
      expect(old.closed, isTrue);
      expect(engines, hasLength(2));
      expect(engines.last.setParameters!['database_encryption_key'], 'fixture');
    });
  }

  for (final event in ['readerError', 'readerDone']) {
    test('M30 idle login retires and can resume after $event', () async {
      final old = _DroppedReader();
      final logs = <String>[];
      make(engine: () => engines.isEmpty ? old : _Engine(), log: logs.add);
      addTearDown(service.dispose);
      final previous = await ready();
      final login = previous.bridgeLogin;
      expect(login, isNotNull);
      old.emit({'@type': event});
      await _until(service, () => previous.auth == TgAuth.closed);
      expect(previous.bridgeLogin, isNull);
      expect(previous.chats, isEmpty);
      expect(logs.join(), isNot(contains('private')));
      expect(engines, hasLength(1));
      final resumed = await ready();
      expect(resumed.bridgeLogin, isNotNull);
      expect(resumed.bridgeLogin, isNot(same(login)));
      expect(old.closes, 1);
      expect(engines, hasLength(2));
      expect(account?['dbKey'], 'fixture');
    });
  }

  test('M30 late parameter rejection cannot retire a ready login', () async {
    final old = _Engine()
      ..refuseStartup = 'setTdlibParameters'
      ..releaseStartup = Completer<void>();
    final logs = <String>[];
    make(engine: () => old, log: logs.add);
    addTearDown(service.dispose);
    final current = await ready();
    final login = current.bridgeLogin;
    expect(login, isNotNull);
    old.releaseStartup!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(current.bridgeLogin, same(login));
    expect(current.auth, TgAuth.ready);
    expect(current.authError, isNull);
    expect(old.closes, 0);
    expect(logs, isEmpty);
  });

  test(
    'M30 the package needs every JSON entry point before allocating a client',
    () {
      const required = {
        'td_create_client_id',
        'td_send',
        'td_receive',
        'td_execute',
      };
      expect(NativeTdEngine.supportsJsonApi(required.contains), isTrue);
      for (final absent in required) {
        final incomplete = {...required}..remove(absent);
        expect(
          NativeTdEngine.supportsJsonApi(incomplete.contains),
          isFalse,
          reason: absent,
        );
      }
    },
  );

  test(
    'M30 a synchronous reader failure can be retried without a second reader',
    () async {
      var started = 0;
      final exit = Completer<void>();
      final supervisor = TdReaderSupervisor(() {
        if (++started == 1) throw StateError('reader unavailable');
        return Future.value(
          TdReaderHandle(
            exited: exit.future,
            requestStop: () => exit.complete(),
          ),
        );
      });
      await expectLater(supervisor.ensure(), throwsStateError);
      expect(supervisor.running, isFalse);
      await Future.wait([supervisor.ensure(), supervisor.ensure()]);
      expect(started, 2);
      expect(supervisor.running, isTrue);
      await supervisor.stopIfIdle(0);
      expect(supervisor.running, isFalse);
    },
  );

  for (final failed in [false, true]) {
    test(
      'M30 stop during reader startup waits for exit, failed=$failed',
      () async {
        final starting = Completer<TdReaderHandle>();
        final exit = Completer<void>();
        final stopping = Completer<void>();
        final last = Completer<void>();
        var starts = 0;
        var deaths = 0;
        final supervisor = TdReaderSupervisor(
          () => ++starts == 1
              ? starting.future
              : Future.value(
                  TdReaderHandle(
                    exited: last.future,
                    requestStop: () => last.complete(),
                  ),
                ),
          onDied: () => deaths++,
        );
        final original = supervisor.ensure();
        final stop = supervisor.stopIfIdle(0);
        final again = supervisor.stopIfIdle(0);
        final next = supervisor.ensure();
        if (failed) {
          final failure = expectLater(original, throwsStateError);
          starting.completeError(StateError('unavailable'));
          await failure;
        } else {
          starting.complete(
            TdReaderHandle(
              exited: exit.future,
              requestStop: () => stopping.complete(),
            ),
          );
          await original;
          await stopping.future.timeout(const Duration(seconds: 2));
          expect(starts, 1);
          exit.complete();
        }
        await Future.wait([stop, again, next]);
        expect(starts, 2);
        expect(deaths, 0);
        expect(supervisor.running, isTrue);
        await supervisor.stopIfIdle(0);
        expect(supervisor.running, isFalse);
        expect(last.isCompleted, isTrue);
      },
    );
  }

  test('M30 shutdown waits for the closed update and finalizes once', () async {
    var requests = 0;
    var finished = 0;
    final closing = TdShutdown(
      request: () async {
        requests++;
      },
      onClosed: () => finished++,
    );
    final first = closing.close();
    final second = closing.close();
    await Future<void>.delayed(Duration.zero);
    expect(requests, 1);
    expect(closing.retiring, isTrue);
    expect(closing.closed, isFalse);
    expect(finished, 0);
    closing.confirm();
    closing.confirm();
    await Future.wait([first, second]);
    await closing.close();
    expect(finished, 1);
    expect(requests, 1);
  });

  test('M30 timeout preserves a late shutdown confirmation', () async {
    var finished = 0;
    final closing = TdShutdown(
      request: () async => throw const TdError(401, 'logging out'),
      onClosed: () => finished++,
      timeout: Duration.zero,
    );
    await expectLater(closing.close(), throwsA(isA<TimeoutException>()));
    expect(closing.retiring, isTrue);
    expect(closing.closed, isFalse);
    expect(finished, 0);
    closing.confirm();
    await closing.close();
    expect(finished, 1);
  });

  if (Platform.isLinux) {
    test('M30 the Linux lookup includes the release bundle library', () {
      final bundle = File(Platform.resolvedExecutable).parent;
      expect(
        tdjsonLibraryCandidates(),
        contains('${bundle.path}/lib/libtdjson.so'),
      );
    });
  }

  for (final change in ['profile', 'key', 'dispose']) {
    test(
      'M30 stale disable preserves another database after $change',
      () async {
        final requested = Completer<void>();
        final release = Completer<Directory>();
        final file = File('${root.path}/telegram/db/local');
        await file.create(recursive: true);
        make(
          directory: () {
            requested.complete();
            return release.future;
          },
        );
        final disabling = service.disable();
        await requested.future;
        switch (change) {
          case 'profile':
            profile = Object();
          case 'key':
            account = {'enabled': true, 'dbKey': 'other'};
          case 'dispose':
            service.dispose();
        }
        final current = account;
        release.complete(root);
        await disabling;
        expect(await file.exists(), isTrue);
        expect(account, same(current));
        if (change != 'dispose') service.dispose();
      },
    );
  }

  test('M30 unread and chat cache wait for a valid current actor', () async {
    make(engine: () => _Engine()..malformedActor = true);
    addTearDown(service.dispose);
    await service.start();
    await _until(service, () => service.client?.retryChats != null);
    final client = service.client!;
    expect(client.chatList(), isEmpty);
    expect(client.selfUserId, 0);
    expect(await client.openChat(10), isFalse);
    final engine = engines.single..malformedActor = false;
    expect(
      engine.requests.map((r) => r['@type']),
      isNot(contains(anyOf('openChat', 'loadChats'))),
    );
    client.retryChats!();
    await ready();
    expect(await client.openChat(10, captureUnread: true), isTrue);
    expect(client.firstUnreadAnchor(10), 2);
    expect(client.chats[10]!.unread, 2);
  });

  for (final actor in [1 << 53, '${1 << 53}', '001']) {
    test(
      'M30 getMe rejects ${actor.runtimeType} $actor before opening chats',
      () async {
        make(engine: () => _Engine()..actorId = actor);
        addTearDown(service.dispose);
        await service.start();
        final client = service.client!;
        await _until(
          service,
          () => client.retryChats != null || client.bridgeLogin != null,
        );
        expect(client.selfUserId, 0);
        expect(client.bridgeLogin, isNull);
        expect(client.chatList(), isEmpty);
        expect(
          engines.single.requests.map((row) => row['@type']),
          isNot(contains('loadChats')),
        );
        final max = (1 << 53) - 1;
        engines.single.actorId = '$max';
        client.retryChats!();
        await ready();
        expect(client.selfUserId, max);
        expect(client.bridgeLogin, isNotNull);
      },
    );
  }

  test('M30 failed startup and closed clients can be restarted', () async {
    make(engine: () => _Engine()..refuseSubscription = engines.isEmpty);
    addTearDown(service.dispose);
    await expectLater(service.start(), throwsStateError);
    expect(engines.single.closes, 1);
    expect(service.client, isNull);
    final client = await ready();
    await client.close();
    final current = await ready();
    expect(current, isNot(same(client)));
    expect(engines, hasLength(3));
    expect(engines[1].closes, 1);
  });

  test('M30 stop cancels a pending open before reconnect', () async {
    final lookup = Completer<void>();
    final release = Completer<Directory>();
    var lookups = 0;
    make(
      probe: () => true,
      directory: () async {
        if (++lookups != 1) return root;
        lookup.complete();
        return release.future;
      },
    );
    addTearDown(service.dispose);
    final starting = service.start();
    await lookup.future;
    final stale = service.start();
    final stopping = service.stop();
    final again = service.stop();
    final reconnect = service.start();
    release.complete(root);
    await Future.wait([starting, stale, stopping, again, reconnect]);
    await _until(service, () => service.client?.bridgeLogin != null);
    expect(lookups, 2);
    expect(engines, hasLength(1));
    expect(engines.single.closes, 0);
    expect(engines.single.setParameters!['database_encryption_key'], 'fixture');
  });

  test(
    'M30 a failed close blocks deletion and a second database opener',
    () async {
      make();
      addTearDown(service.dispose);
      final file = File('${root.path}/telegram/db/local');
      await file.create(recursive: true);
      await ready();
      final first = engines.single..refuseClose = true;
      await service.stop();
      await service.start();
      expect(engines, hasLength(1));
      expect(service.client, isNull);
      await expectLater(service.disable(), throwsStateError);
      expect(await file.exists(), isTrue);
      expect(account?['dbKey'], 'fixture');
      first.refuseClose = false;
      await ready();
      expect(first.closed, isTrue);
      expect(engines, hasLength(2));
    },
  );

  test('M30 a stale latest page cannot prove an unread anchor', () async {
    make();
    addTearDown(service.dispose);
    final client = await ready();
    final engine = engines.single;
    await client.openChat(10);
    engine.page = [_Engine.row(2), _Engine.row(1)];
    expect(await client.openChat(10, captureUnread: true), isFalse);
    expect(client.firstUnreadAnchor(10), isNull);
    expect(client.readTarget(10), isNull);
    expect(client.messagesOf(10).map((m) => m.id), [1, 2, 3]);
    engine.page = null;
    expect(await client.openChat(10, captureUnread: true), isTrue);
    expect(client.firstUnreadAnchor(10), 2);
    expect(client.readTarget(10)?.id, 3);
    engine.page = [FakeTdEngine.message(id: 3, chatId: 10, text: 'stale')];
    await client.loadOlder(10);
    expect(client.messagesOf(10).last.content.text, 'row3');
    expect(client.historyComplete(10), isFalse);
    engine.page = [FakeTdEngine.message(id: 1, chatId: 10, text: 'stale')];
    await client.loadOlder(10);
    expect(client.messagesOf(10).first.content.text, 'row1');
    expect(client.historyComplete(10), isTrue);
  });

  test(
    'M30 overlap can fill a gap without replacing rows or marking read',
    () async {
      make();
      addTearDown(service.dispose);
      final client = await ready();
      final engine = engines.single;
      await client.openChat(10);
      engine.page = [
        _Engine.row(1),
        FakeTdEngine.message(id: 3, chatId: 10, text: 'stale'),
        _Engine.row(4),
      ];
      await client.loadOlder(10);
      expect(client.messagesOf(10).map((m) => m.content.text), [
        'row1',
        'row2',
        'row3',
        'row4',
      ]);
      expect(client.readTarget(10), isNull);
      expect(client.historyComplete(10), isFalse);
      engine.page = [for (var i = 4; i > 0; i--) _Engine.row(i)];
      expect(await client.openChat(10), isTrue);
      expect(client.readTarget(10)?.id, 4);
    },
  );

  test('M30 local search reads one filtered history page at a time', () async {
    make(
      engine: () {
        final engine = _Engine();
        engine.addChat(
          10,
          'Group',
          type: 'group',
          unread: 2,
          messages: [
            for (var id = 1; id <= 100; id++) _Engine.row(id),
            FakeTdEngine.message(id: 101, chatId: 10, text: 'Private note'),
            FakeTdEngine.message(
              id: 102,
              chatId: 10,
              content: {
                '@type': 'messageDocument',
                'caption': {'text': 'Project notes'},
                'document': {
                  'file_name': 'DRAFT.PDF',
                  'document': {'id': 42, 'size': 100, 'local': {}},
                },
              },
            ),
          ],
        );
        return engine;
      },
    );
    addTearDown(service.dispose);
    final client = await ready();
    final engine = engines.single;
    client.mods.hiddenWords = ['private'];
    expect(await client.openChat(10), isTrue);
    final chat = client.chats[10]!;
    final before = client.messagesOf(10);
    final requests = engine.requests.length;
    final page = client.searchHistory(chat)!;
    expect(client.searchHistory(chat), isNull);
    Future<List<int>> matches(String text, int visible) async {
      final value = await page.search(text, stillCurrent: () => true);
      expect(value!.total, visible);
      return [for (final row in value.rows) row.id];
    }

    expect(await matches('  pRoJect ', 49), [102]);
    expect(await matches('.pdf', 49), [102]);
    expect(await matches('note', 49), [102]);
    expect(await matches('private', 49), isEmpty);
    expect(await matches('row52', 49), isEmpty);
    expect(await page.search('x' * 257, stillCurrent: () => true), isNull);
    expect(engine.requests, hasLength(requests));
    // A foreign row invalidates this entire older page, preserving the
    // viewer and cursor for an explicit retry.
    engine.page = [
      _Engine.row(52),
      {..._Engine.row(51), 'chat_id': 11},
    ];
    expect(await page.load(stillCurrent: () => true), isFalse);
    expect(await matches('project', 49), [102]);
    engine.page = null;
    expect(await page.load(stillCurrent: () => true), isTrue);
    expect(await matches('row52', 50), [52]);
    expect(await matches('project', 50), isEmpty);
    expect(await page.load(stillCurrent: () => true), isTrue);
    expect(await matches('row', 2), [2, 1]);
    expect(await page.load(stillCurrent: () => true), isTrue);
    expect(page.canContinue, isFalse);
    expect(engine.requests.skip(requests).map((r) => r['from_message_id']), [
      53,
      53,
      3,
      1,
    ]);
    expect(
      engine.requests
          .skip(requests)
          .every((r) => r['@type'] == 'getChatHistory'),
      isTrue,
    );
    expect(client.messagesOf(10), before);
    expect(chat.unread, 2);
    expect(sent(), isEmpty);
    page.close();
    expect(await page.search('row', stillCurrent: () => true), isNull);
  });

  test(
    'M30 local channel search cancels a stale scan without fetching',
    () async {
      make(
        engine: () {
          final engine = _Engine();
          engine.addChat(
            10,
            'Channel',
            type: 'channel',
            messages: [for (var id = 1; id <= 60; id++) _Engine.row(id)],
          );
          return engine;
        },
      );
      addTearDown(service.dispose);
      final client = await ready();
      expect(await client.openChat(10), isTrue);
      final engine = engines.single;
      final requests = engine.requests.length;
      final page = client.searchHistory(client.chats[10]!)!;
      expect(page.canContinue, isFalse);
      expect(await page.load(stillCurrent: () => true), isFalse);
      var sameQuery = true;
      final scan = page.search('row', stillCurrent: () => sameQuery);
      sameQuery = false;
      expect(await scan, isNull);
      final result = await page.search('row60', stillCurrent: () => true);
      expect(result!.rows.single.id, 60);
      final replaced = page.search('row', stillCurrent: () => true);
      client.mods.hiddenWords = ['row'];
      client.refresh();
      expect(await replaced, isNull);
      expect(page.visibleRows, isEmpty);
      expect(engine.requests, hasLength(requests));
    },
  );

  test('M30 rejoining a channel cannot revive a held history search', () async {
    make(
      engine: () => _Engine()
        ..addChat(
          10,
          'Channel',
          type: 'channel',
          messages: [for (var id = 1; id <= 60; id++) _Engine.row(id)],
        ),
    );
    addTearDown(service.dispose);
    final client = await ready();
    expect(await client.openChat(10), isTrue);
    final chat = client.chats[10]!;
    final engine = engines.single;
    Future<void> membership(bool member) async {
      engine.emit({
        '@type': 'updateSupergroup',
        'supergroup': {
          '@type': 'supergroup',
          'id': 10,
          'is_channel': true,
          'status': {
            '@type': member ? 'chatMemberStatusMember' : 'chatMemberStatusLeft',
          },
        },
      });
      await _until(service, () => chat.channelMember == member);
    }

    await membership(true);
    final page = client.searchHistory(chat)!;
    expect(page.canContinue, isTrue);
    final before = client.messagesOf(10);
    engine.holdHistory = true;
    final held = page.load(stillCurrent: () => true);
    try {
      await engine.historyStarted.future;
      await membership(false);
      expect(page.current, isFalse);
      await membership(true);
    } finally {
      engine.releaseHistory.complete();
    }
    expect(await held, isFalse);
    expect(page.visibleRows, isEmpty);
    expect(client.messagesOf(10), before);
    expect(client.searchHistory(chat)!.canContinue, isTrue);
  });

  test(
    'M30 newer results expire on login change during cursor replay',
    () async {
      make(
        engine: () => _Engine()
          ..addChat(
            10,
            'History',
            messages: [for (var id = 1; id <= 150; id++) _Engine.row(id)],
          ),
      );
      addTearDown(service.dispose);
      final client = await ready();
      expect(await client.openChat(10), isTrue);
      final page = client.searchHistory(client.chats[10]!)!;
      expect(await page.load(stillCurrent: () => true), isTrue);
      expect(await page.load(stillCurrent: () => true), isTrue);
      expect(page.visibleRows.first.id, 50);
      final engine = engines.single..holdHistory = true;
      final held = page.load(stillCurrent: () => true, newer: true);
      try {
        await engine.historyStarted.future;
        expect(await page.load(stillCurrent: () => true, newer: true), isFalse);
        await service.stop();
      } finally {
        engine.releaseHistory.complete();
      }
      expect(await held, isFalse);
      expect(page.canGoNewer, isFalse);
      expect(page.visibleRows, isEmpty);
      expect((await ready()).messagesOf(10), isEmpty);
    },
  );

  test(
    'M30 newer results bound cursor memory and return to current local rows',
    () async {
      make(
        engine: () => _Engine()
          ..addChat(
            10,
            'History',
            messages: [for (var id = 1000; id < 1050; id++) _Engine.row(id)],
          ),
      );
      addTearDown(service.dispose);
      final client = await ready();
      expect(await client.openChat(10), isTrue);
      final page = client.searchHistory(client.chats[10]!)!;
      final engine = engines.single;
      const pages = maxTelegramMessagesPerChat + 3;
      for (var i = 1; i <= pages; i++) {
        engine.page = [_Engine.row(1000 - i)];
        expect(await page.load(stillCurrent: () => true), isTrue);
      }
      engine.incoming(1050);
      await Future<void>.delayed(Duration.zero);
      for (var i = pages - 1; i >= 4; i--) {
        engine.page = [_Engine.row(1000 - i)];
        expect(await page.load(stillCurrent: () => true, newer: true), isTrue);
        expect(page.visibleRows.single.id, 1000 - i);
      }
      final requests = engine.requests.length;
      expect(await page.load(stillCurrent: () => true, newer: true), isTrue);
      expect(page.canGoNewer, isFalse);
      expect(await page.load(stillCurrent: () => true, newer: true), isFalse);
      expect(page.visibleRows.first.id, 1050);
      expect(page.visibleRows.last.id, 1000);
      expect(engine.requests, hasLength(requests));
      expect(client.messagesOf(10), page.visibleRows.reversed.toList());
    },
  );

  test('M30 a retired login never receives an old search page', () async {
    make();
    addTearDown(service.dispose);
    final client = await ready();
    expect(await client.openChat(10), isTrue);
    final engine = engines.single..holdHistory = true;
    final page = client.searchHistory(client.chats[10]!)!;
    final older = page.load(stillCurrent: () => true);
    await engine.historyStarted.future;
    await service.stop();
    engine.releaseHistory.complete();
    expect(await older, isFalse);
    expect(page.visibleRows, isEmpty);
    expect(await page.search('row', stillCurrent: () => true), isNull);
    final next = await ready();
    expect(next, isNot(same(client)));
    expect(next.messagesOf(10), isEmpty);
  });

  test('M30 a live rollover makes earlier history available again', () async {
    const cap = maxTelegramMessagesPerChat;
    make(
      engine: () {
        final engine = _Engine();
        engine.addChat(
          10,
          'Chat',
          messages: [for (var id = 1; id <= cap; id++) _Engine.row(id)],
        );
        return engine;
      },
    );
    addTearDown(service.dispose);
    final client = await ready();
    for (var offset = 0; offset < cap; offset += 100) {
      await client.loadOlder(10, limit: 100);
    }
    await client.loadOlder(10);
    expect(client.historyComplete(10), isTrue);
    final chat = client.chats[10]!;
    expect(client.canBrowseEarlier(chat), isFalse);
    final engine = engines.single;
    engine.incoming(cap + 2);
    engine.incoming(cap + 1);
    engine.incoming(cap + 1);
    await Future<void>.delayed(Duration.zero);
    expect(client.messagesOf(10).map((m) => m.id), [
      for (var id = 3; id <= cap + 2; id++) id,
    ]);
    expect(client.historyComplete(10), isFalse);
    final page = client.earlierHistory(chat)!;
    expect(await page.load(stillCurrent: () => true), isTrue);
    // The earlier viewer feeds a reverse ListView. Its first row is
    // the one immediately preceding the live window.
    expect(page.visibleRows.map((m) => m.id), [2, 1]);
    expect(page.visibleRows.first.id + 1, client.messagesOf(10).first.id);
    expect(await page.load(stillCurrent: () => true), isTrue);
    expect(page.canContinue, isFalse);
    expect(page.visibleRows.map((m) => m.id), [2, 1]);
    page.close();
  });

  test(
    'M30 logout retires receipts and history before the engine responds',
    () async {
      make();
      addTearDown(service.dispose);
      final client = await ready();
      final engine = engines.single;
      await client.openChat(10, captureUnread: true);
      expect(client.readTarget(10)?.id, 3);
      engine.holdHistory = true;
      final history = client.openChat(10, captureUnread: true);
      await engine.historyStarted.future;
      final logout = client.logOut();
      await client.markRead(10);
      await expectLater(client.sendText(10, 'retired'), throwsStateError);
      await expectLater(client.translate('retired'), throwsStateError);
      await expectLater(client.react(10, 2, '👍'), throwsStateError);
      expect(() => client.exportChat(10), throwsStateError);
      engine.releaseHistory.complete();
      expect(await history, isFalse);
      expect(client.firstUnreadAnchor(10), isNull);
      expect(client.messagesOf(10), isEmpty);
      expect(client.readTarget(10), isNull);
      expect(
        engine.requests.map((r) => r['@type']),
        isNot(contains('viewMessages')),
      );
      engine.logout.complete();
      await logout;
    },
  );

  test('M30 late authorization cannot reopen an explicit logout', () async {
    make();
    addTearDown(service.dispose);
    final client = await ready();
    final engine = engines.single;
    await client.openChat(10);
    final before = engine.requests.length;
    final logout = client.logOut();
    final duplicate = client.logOut();
    for (final state in [
      'authorizationStateReady',
      'authorizationStateWaitTdlibParameters',
      'authorizationStateWaitOtherDeviceConfirmation',
      'authorizationStateReady',
    ]) {
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': state, 'link': 'retired'},
      });
    }
    engine.incoming(4);
    await Future<void>.delayed(Duration.zero);
    expect(client.bridgeLogin, isNull);
    expect(client.selfUserId, 0);
    expect(client.ownNameRevision, isNull);
    expect(client.chats, isEmpty);
    expect(client.qrLink, isNull);
    await expectLater(client.sendText(10, 'retired'), throwsStateError);
    await expectLater(client.submitPhone('retired'), throwsStateError);
    await client.closeChat(10);
    expect(engine.requests, hasLength(before));
    expect(engine.logoutRequests, 1);
    engine.logout.complete();
    await Future.wait([logout, duplicate]);
    await _until(client, () => client.auth == TgAuth.loggedOut);
    expect(batches, isEmpty);
  });

  test('M30 only the latest confirmed visible row is read', () async {
    make();
    addTearDown(service.dispose);
    final client = await ready();
    final engine = engines.single;
    await client.openChat(10);
    client.mods.hiddenWords = ['row3'];
    await client.markRead(10);
    client.mods.hiddenWords = [];
    engine.emit({
      '@type': 'updateChatLastMessage',
      'chat_id': 10,
      'last_message': _Engine.row(4),
    });
    await Future<void>.delayed(Duration.zero);
    await client.markRead(10);
    engine.incoming(4);
    await Future<void>.delayed(Duration.zero);
    await client.markRead(10);
    engine.emit({
      '@type': 'updateDeleteMessages',
      'chat_id': 10,
      'is_permanent': true,
      'message_ids': [4],
    });
    await Future<void>.delayed(Duration.zero);
    await client.markRead(10);
    final viewed = engine.requests.where((r) => r['@type'] == 'viewMessages');
    expect(viewed.single['message_ids'], [4]);
    await Future.wait([client.close(), client.close()]);
    expect(client.readTarget(10), isNull);
    expect(client.messagesOf(10), isEmpty);
    expect(engine.closes, 1);
  });

  test('M30 a resumed bridge keeps only the current database login', () async {
    make();
    await ready();
    engines.single.incoming(4);
    await Future<void>.delayed(Duration.zero);
    await service.stop();
    account = {'enabled': true, 'dbKey': 'new'};
    await ready();
    engines.last.incoming(5);
    await Future<void>.delayed(Duration.zero);
    service.dispose();
    expect(sent(), ['row5']);
  });

  test(
    'M30 message and chat protections suppress exports and revoke queued copies',
    () async {
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramContentAccess.native, mode == '1');
      make();
      final client = await ready();
      final engine = engines.single;
      final chat = client.chats[10]!;
      void protect(bool value) => engine.emit({
        '@type': 'updateChatHasProtectedContent',
        'chat_id': 10,
        'has_protected_content': value,
      });
      engine.incoming(4);
      await Future<void>.delayed(Duration.zero);
      final original = client.visibleMessage(10, 4)!;
      final forward = TelegramForward.prepare(client, original)!;
      expect(client.exportChat(10), contains('row4'));
      protect(true);
      engine.incoming(5);
      await Future<void>.delayed(Duration.zero);
      expect(forward.current, isFalse);
      expect(chat.access(original).copy, isFalse);
      expect(client.exportChat(10), isNot(contains('row4')));
      expect(client.visibleMessage(10, 5)?.content.text, 'row5');
      protect(false);
      for (final value in [false, 'true', null]) {
        engine.emit({
          '@type': 'updateNewMessage',
          'message': {..._Engine.row(6), 'can_be_saved': value},
        });
      }
      engine.incoming(7);
      engine.incoming(8);
      engine.emit({
        '@type': 'updateNewMessage',
        'message': {..._Engine.row(8), 'can_be_saved': false},
      });
      await Future<void>.delayed(Duration.zero);
      final blocked = client.visibleMessage(10, 6)!;
      expect(chat.access(blocked.copyWith(senderName: 'new')).copy, isFalse);
      expect(TelegramForward.prepare(client, blocked), isNull);
      expect(client.exportChat(10), isNot(contains('row6')));
      expect(client.exportChat(10), contains('row7'));
      service.dispose();
      expect(sent(), ['row7']);
    },
  );

  test('M30 protected photos can only use the built-in viewer', () {
    final chat = TgChat(
      id: 10,
      title: 'Protected',
      kind: TgChatKind.private,
      hasProtectedContent: true,
    );
    final row = TgMessage.parse(_Engine.row(1))!;
    for (final kind in [
      TgContentKind.photo,
      TgContentKind.voice,
      TgContentKind.document,
      TgContentKind.video,
    ]) {
      final message = row.copyWith(content: TgContent(kind));
      final access = chat.access(message);
      expect(
        access.fetch,
        kind == TgContentKind.photo || kind == TgContentKind.voice,
      );
      expect(access.copy, isFalse);
      expect(access.external, isFalse);
      expect(access.forward, isFalse);
      expect(access.bridge, isFalse);
    }
    final fresh = TgChat.parse({'id': 10}, selfUserId: 1, previous: chat)!;
    expect(fresh.hasProtectedContent, isTrue);
    final deleted = TgMessage.parse({
      ..._Engine.row(1),
      'self_destruct_in': 2,
    })!;
    expect(
      chat
          .access(
            deleted.copyWith(content: const TgContent(TgContentKind.photo)),
          )
          .fetch,
      isFalse,
    );
  });

  test('M30 the bridge checks permission at collection and at flush', () async {
    var allowed = false;
    make(canBridge: () => allowed);
    await ready();
    final engine = engines.single;
    engine.incoming(4);
    await Future<void>.delayed(Duration.zero);
    allowed = true;
    engine.incoming(5);
    await Future<void>.delayed(Duration.zero);
    service.dispose();
    expect(sent(), ['row5']);
    batches.clear();
    make(canBridge: () => allowed);
    await ready();
    engines.last.incoming(6);
    await Future<void>.delayed(Duration.zero);
    allowed = false;
    service.dispose();
    expect(sent(), isEmpty);
  });

  test(
    'M30 sign-out errors are redacted and retriable without erasure',
    () async {
      final logs = <String>[];
      make(log: logs.add);
      addTearDown(service.dispose);
      final file = File('${root.path}/telegram/db/local');
      await file.create(recursive: true);
      final client = await ready();
      final engine = engines.single..refuseLogout = true;
      engine.logout.complete();
      await expectLater(service.disable(), throwsStateError);
      expect(logs.single, contains('TdError'));
      expect(logs.single, isNot(contains('private detail')));
      expect(account?['dbKey'], 'fixture');
      expect(service.client, same(client));
      expect(await file.exists(), isTrue);
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      engine.emit({
        '@type': 'updateFile',
        'file': {
          'id': 42,
          'local': {'is_downloading_active': true},
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(client.files.containsKey(42), isFalse);
      expect(client.activeDownloads, isEmpty);
      await expectLater(client.download(TgFile(id: 42)), throwsStateError);
      await expectLater(
        client.cancelDownload(TgFile(id: 42)),
        throwsStateError,
      );
      engine.refuseLogout = false;
      await service.disable();
      expect(engine.logoutRequests, 2);
      expect(service.client, isNull);
      expect(account, isNull);
      expect(await file.exists(), isFalse);
    },
  );

  test(
    'M30 edits, deletions and local filters retire pending bridge copies',
    () async {
      make();
      final client = await ready();
      final engine = engines.single;
      for (final id in [4, 5, 6, 7]) {
        engine.incoming(id);
      }
      engine.emit({
        '@type': 'updateNewMessage',
        'message': {
          ..._Engine.row(8),
          'is_outgoing': true,
          'scheduling_state': {'@type': 'messageSchedulingStateSendWhenOnline'},
        },
      });
      await Future<void>.delayed(Duration.zero);
      engine.emit({
        '@type': 'updateMessageContent',
        'chat_id': 10,
        'message_id': 4,
        'new_content': _Engine.row(9)['content'],
      });
      for (final cached in [false, true]) {
        engine.emit({
          '@type': 'updateDeleteMessages',
          'chat_id': 10,
          'message_ids': [cached ? 7 : 5],
          'is_permanent': true,
          'from_cache': cached,
        });
      }
      client.mods.hiddenWords = ['row6'];
      await Future<void>.delayed(Duration.zero);
      service.dispose();
      expect(sent(), ['row7']);
    },
  );

  test('M30 late copies survive a restart and stop counting at eviction', () {
    Map<String, dynamic> row(int id, {bool outgoing = false}) => {
      'chat': '10',
      'id': '$id',
      'text': 'row$id',
      'out': outgoing,
      'title': 'title$id',
      'at': '2026-01-02T00:00:00Z',
    };
    var inbox = TelegramBridgeInbox();
    final cap = TelegramBridgeInbox.maxMessagesPerChat;
    for (var id = 2; id <= cap; id++) {
      inbox.accept(row(id));
    }
    inbox.chats['10']!.unread = 0;
    expect(inbox.accept(row(1)), isTrue);
    inbox = TelegramBridgeInbox.fromJson(inbox.toJson());
    final chat = inbox.chats['10']!;
    expect(chat.unread, 1);
    expect(chat.messages.first.id, '1');
    expect(chat.title, 'title$cap');
    expect(inbox.accept(row(cap + 1, outgoing: true)), isTrue);
    expect(chat.unread, 0);
    expect(inbox.accept(row(1)), isFalse);
    expect(chat.unread, 0);
    expect(chat.title, 'title${cap + 1}');
    for (var id = cap + 2; id <= cap * 3; id++) {
      inbox.accept(row(id));
    }
    expect(chat.unread, cap);
    expect(
      TelegramBridgeInbox.fromJson(inbox.toJson()).chats['10']!.unread,
      cap,
    );
  });
}

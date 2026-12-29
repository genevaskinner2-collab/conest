import 'dart:async';
import 'dart:io';
import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_client.dart';
import 'package:conest/src/telegram/telegram_devices.dart';
import 'package:conest/src/ui/telegram_devices.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

Map<String, Object?> _device(
  String id,
  String model,
  int last, {
  bool local = false,
}) => {
  '@type': 'session',
  'id': id,
  'is_current': local,
  'api_id': 7,
  'device_model': model,
  'application_name': 'Fixture',
  'platform': 'OS',
  'log_in_date': 1,
  'last_active_date': last,
  'ip_address': 'unused-fixture-address',
};

class _Engine extends FakeTdEngine {
  _Engine() : super(loggedIn: true);
  final devices = [
    _device('-9007199254740993', 'Desk', 10),
    _device('0', 'Phone', 2, local: true),
  ];
  final ended = <Object?>[];
  int rosters = 0;
  int loads = 0;
  bool offline = false;
  Completer<void>? paused;

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'getActiveSessions':
        rosters++;
        await paused?.future;
        return {'@type': 'sessions', 'sessions': devices};
      case 'terminateSession':
        ended.add(request['session_id']);
        devices.removeWhere((d) => d['id'] == ended.last);
        return {'@type': 'ok'};
      case 'loadChats':
        loads++;
        if (offline) throw const TdError(503, 'offline');
    }
    return super.send(request, timeout: timeout);
  }

  void connection(String type) => emit({
    '@type': 'updateConnectionState',
    'state': {'@type': type},
  });
}

void main() {
  late _Engine engine;
  late TelegramClient client;
  late TelegramDevices devices;

  setUp(() {
    engine = _Engine();
    client = TelegramClient(
      engine: engine,
      keys: const TelegramApiKeys(1, 'fake'),
      databaseKey: 'fake',
      databaseDirectory: 'unused',
      filesDirectory: 'unused',
    );
    addTearDown(client.dispose);
  });
  Future<void> start() async {
    await client.start();
    await Future<void>.delayed(Duration.zero);
    devices = TelegramDevices(client, client.bridgeLogin!);
  }

  bool current() => true;

  test(
    'M30 current device is first and never a remote sign-out target',
    () async {
      await start();
      final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
      if (mode != null) expect(TelegramDevices.native, mode == '1');
      final rows = await devices.refresh();
      expect(rows.map((d) => d.model), ['Phone', 'Desk']);
      expect(
        await devices.signOutConfirmed(rows.first, stillCurrent: current),
        isFalse,
      );
      expect(
        await devices.signOutConfirmed(rows.last, stillCurrent: current),
        isTrue,
      );
      expect(engine.ended, ['-9007199254740993']);
      expect(engine.rosters, 2);
      expect(
        await devices.signOutConfirmed(rows.last, stillCurrent: current),
        isFalse,
      );
    },
  );
  test(
    'M30 duplicate IDs and multiple current devices invalidate the roster',
    () async {
      await start();
      engine.devices.add(_device('-9007199254740993', 'Elsewhere', 1));
      await expectLater(devices.refresh(), throwsFormatException);
      engine.devices.last = _device('3', 'Also local', 9, local: true);
      await expectLater(devices.refresh(), throwsFormatException);
      expect(engine.ended, isEmpty);
    },
  );
  test(
    'M30 remote identity change or login switch retires confirmation',
    () async {
      await start();
      final old = (await devices.refresh()).last;
      engine.devices.first['log_in_date'] = 5;
      expect(
        await devices.signOutConfirmed(old, stillCurrent: current),
        isFalse,
      );
      final next = (await devices.refresh()).last;
      engine.paused = Completer();
      final pending = expectLater(
        devices.signOutConfirmed(next, stillCurrent: current),
        throwsStateError,
      );
      client.retireSession();
      engine.paused!.complete();
      await pending;
      expect(engine.ended, isEmpty);
    },
  );
  test(
    'M30 reconnect retries an already failed list once without sending',
    () async {
      engine.offline = true;
      await start();
      expect(client.retryChats, isNotNull);
      expect(engine.loads, 2);
      engine.offline = false;
      for (final type in [
        'connectionStateWaitingForNetwork',
        'connectionStateConnecting',
        'connectionStateReady',
        'connectionStateReady',
      ]) {
        engine.connection(type);
      }
      await Future<void>.delayed(Duration.zero);
      expect(client.connection, TelegramConnection.online);
      expect(engine.loads, 4);
      expect(client.retryChats, isNull);
      expect(
        engine.requests.where((r) => r['@type'] == 'sendMessage'),
        isEmpty,
      );
    },
  );

  testWidgets('M30 remote device sign-out requires explicit confirmation', (
    tester,
  ) async {
    await client.start();
    await tester.pump();
    devices = TelegramDevices(client, client.bridgeLogin!);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: TelegramDevicesScreen(
          devices: devices,
          session: client,
          current: current,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('unused-fixture-address'), findsNothing);
    expect(find.byIcon(Icons.logout), findsOneWidget);
    await tester.tap(find.byIcon(Icons.logout));
    await tester.pumpAndSettle();
    expect(engine.ended, isEmpty);
    await tester.tap(
      find.byKey(const ValueKey('telegram-confirm-device-logout')),
    );
    await tester.pumpAndSettle();
    expect(engine.ended, ['-9007199254740993']);
    expect(find.text('Desk'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

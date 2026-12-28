import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/matrix_verification_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Api implements MatrixNativeApi {
  final ops = <String>[];
  Completer<Map<String, dynamic>>? confirming;
  final _events = StreamController<Map<String, dynamic>>.broadcast();

  void emit(Map<String, dynamic> event) => _events.add(event);

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    ops.add(op);
    if (op == 'login_password') {
      return {
        'userId': '@a:x',
        'deviceId': 'fixture',
        'homeserver': parameters['homeserver'],
      };
    }
    if (op == 'verification_confirm' && confirming != null) {
      return confirming!.future;
    }
    return const {};
  }
}

void main() {
  late _Api api;
  late MatrixClientService client;

  // Built inside each test: the widget test's fake clock must own the
  // event streams.
  Future<void> login() => client.signInWithPassword(
    homeserver: 'https://matrix.test',
    user: 'a',
    password: 'fixture',
  );

  Future<void> start() async {
    api = _Api();
    client = MatrixClientService(
      api: api,
      store: () async => (path: '/store', passphrase: 'p'),
      onSession: (_) async {},
    );
    addTearDown(client.dispose);
    await login();
  }

  Future<void> show(WidgetTester tester) async {
    await start();
    return tester.pumpWidget(
      MaterialApp(
        home: MatrixVerificationDialog(
          client: client,
          expectedSession: client.sessionIncarnation,
          userId: '@a:x',
          flowId: 'flow',
          weStarted: true,
        ),
      ),
    );
  }

  Map<String, dynamic> state(String value) => {
    'type': 'verification',
    'flowId': 'flow',
    'state': value,
  };

  testWidgets('waits for the other session to start the comparison', (
    tester,
  ) async {
    await show(tester);
    api.emit(state('ready'));
    await tester.pump();
    // Element started it: we follow instead of starting a second one.
    api.emit(state('started'));
    await tester.pump(const Duration(seconds: 3));
    expect(api.ops, isNot(contains('verification_start_sas')));

    api.emit({
      ...state('emojis'),
      'emojis': [
        {'symbol': '🐶', 'description': 'Dog'},
      ],
    });
    await tester.pump();
    expect(find.text('🐶'), findsOneWidget);
    expect(find.text('They match'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('emoji names show in every language', (tester) async {
    await start();
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MatrixVerificationDialog(
          client: client,
          expectedSession: client.sessionIncarnation,
          userId: '@a:x',
          flowId: 'flow',
          weStarted: true,
        ),
      ),
    );
    api.emit(state('ready'));
    await tester.pump();
    api.emit(state('started'));
    await tester.pump(const Duration(seconds: 3));
    // The names come from Matrix, in the key Matrix uses.
    api.emit({
      ...state('emojis'),
      'emojis': [
        {'symbol': '🐶', 'description': 'Dog'},
      ],
    });
    await tester.pump();
    expect(find.text('Dog'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('starts the comparison when the other session does not', (
    tester,
  ) async {
    await show(tester);
    api.emit(state('ready'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(api.ops, contains('verification_start_sas'));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('verifying another person names them', (tester) async {
    await start();
    await tester.pumpWidget(
      MaterialApp(
        home: MatrixVerificationDialog(
          client: client,
          expectedSession: client.sessionIncarnation,
          userId: '@bob:x',
          flowId: 'flow',
          weStarted: true,
          otherName: 'Bob',
        ),
      ),
    );
    expect(find.text('Verify Bob'), findsOneWidget);
    expect(find.text('Waiting for Bob…'), findsOneWidget);
    api.emit(state('done'));
    await tester.pump();
    expect(
      find.textContaining('Your chats with Bob show as verified'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    expect(api.ops, isNot(contains('verification_cancel')));
  });

  Map<String, dynamic> emojis(String symbol) => {
    ...state('emojis'),
    'emojis': [
      {'symbol': symbol, 'description': 'fixture'},
    ],
  };

  VoidCallback match(WidgetTester tester) => tester
      .widget<FilledButton>(find.widgetWithText(FilledButton, 'They match'))
      .onPressed!;

  testWidgets(
    'Matrix verification lifetime rejects a dialog created for a previous login',
    (tester) async {
      await start();
      final old = client.sessionIncarnation;
      await login();
      await tester.pumpWidget(
        MaterialApp(
          home: MatrixVerificationDialog(
            client: client,
            expectedSession: old,
            userId: '@a:x',
            flowId: 'flow',
            weStarted: true,
          ),
        ),
      );
      api.emit(emojis('🐶'));
      await tester.pump();
      expect(find.text('Unavailable'), findsOneWidget);
      expect(find.text('🐶'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(api.ops, isNot(contains('verification_cancel')));
    },
  );

  testWidgets(
    'Matrix verification lifetime retires taps on a replaced owner even if the client remains signed in',
    (tester) async {
      await start();
      var current = true;
      await tester.pumpWidget(
        MaterialApp(
          home: MatrixVerificationDialog(
            client: client,
            expectedSession: client.sessionIncarnation,
            ownerCurrent: () => current,
            userId: '@a:x',
            flowId: 'flow',
            weStarted: true,
          ),
        ),
      );
      api.emit(emojis('🐶'));
      await tester.pump();
      final confirm = match(tester);
      current = false;
      confirm();
      await client.refreshRooms();
      await tester.pump();
      expect(find.text('Unavailable'), findsOneWidget);
      expect(client.signedIn, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(api.ops.where((op) => op.startsWith('verification_')), isEmpty);
    },
  );

  testWidgets(
    'Matrix verification lifetime drops a pending start after same-ID relogin',
    (tester) async {
      await show(tester);
      api.emit(state('ready'));
      await tester.pump();
      await login();
      api.emit(state('ready'));
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('Unavailable'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(api.ops.where((op) => op.startsWith('verification_')), isEmpty);
    },
  );

  testWidgets(
    'Matrix verification lifetime starts and cancels once per active flow',
    (tester) async {
      await show(tester);
      api.emit(state('ready'));
      api.emit(state('ready'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      api.emit(state('ready'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(
        api.ops.where((op) => op == 'verification_start_sas'),
        hasLength(1),
      );
      expect(api.ops.where((op) => op == 'verification_cancel'), hasLength(1));
    },
  );

  testWidgets(
    'Matrix verification lifetime ignores a replaced comparison and stale login taps',
    (tester) async {
      await show(tester);
      api.emit(state('ready'));
      api.emit(emojis('🐶'));
      await tester.pump();
      final old = match(tester);
      api.emit(emojis('🐱'));
      await tester.pump();
      final current = match(tester);
      old();
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('🐱'), findsOneWidget);
      await login();
      current();
      api.emit(state('done'));
      await tester.pump();
      expect(find.text('🐱'), findsNothing);
      expect(find.text('Unavailable'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(api.ops.where((op) => op.startsWith('verification_')), isEmpty);
    },
  );

  for (final change in ['done', 'relogin']) {
    testWidgets(
      'Matrix verification lifetime ignores a late confirmation after $change',
      (tester) async {
        await show(tester);
        api.emit(emojis('🐶'));
        await tester.pump();
        api.confirming = Completer<Map<String, dynamic>>();
        final confirm = match(tester);
        confirm();
        confirm();
        await tester.pump();
        expect(
          api.ops.where((op) => op == 'verification_confirm'),
          hasLength(1),
        );
        if (change == 'done') {
          api.emit(state('done'));
        } else {
          await login();
        }
        await tester.pump();
        api.confirming!.complete({});
        await tester.pump();
        expect(find.textContaining('Waiting for'), findsNothing);
        expect(
          change == 'done'
              ? find.textContaining('Verified.')
              : find.text('Unavailable'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        expect(api.ops, isNot(contains('verification_cancel')));
      },
    );
  }
}

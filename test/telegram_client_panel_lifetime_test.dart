import 'dart:async';
import 'dart:io';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart' show IdentityRecord;
import 'package:conest/src/telegram/td_engine.dart';
import 'package:conest/src/telegram/telegram_api_keys.dart';
import 'package:conest/src/telegram/telegram_service.dart';
import 'package:conest/src/ui/telegram_client_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

class _Engine extends FakeTdEngine {
  _Engine({super.loggedIn, super.password});

  final calls = <String>[];
  final _pending = <String, (Completer<void>, bool)>{};
  Completer<void>? releaseClose;

  Completer<void> hold(String command, {bool advance = false}) {
    final release = Completer<void>();
    _pending[command] = (release, advance);
    return release;
  }

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final operation = request['@type'] as String;
    calls.add(operation);
    // Reject remote logout before any database cleanup. The retry stays
    // inside the real service and never touches a local directory.
    if (operation == 'logOut') throw const TdError(503, 'offline');
    final pending = _pending.remove(operation);
    if (pending == null) return super.send(request, timeout: timeout);
    final answer = pending.$2
        ? await super.send(request, timeout: timeout)
        : {'@type': 'ok'};
    await pending.$1.future;
    return answer;
  }

  @override
  Future<void> close() async {
    calls.add('close');
    if (releaseClose != null) await releaseClose!.future;
    await super.close();
  }
}

class _EmailEngine extends _Engine {
  _EmailEngine() : super(password: 'two-step');

  final submitted = <Map<String, Object?>>[];
  Completer<void>? delivery;
  final resends = <Map<String, Object?>>[];
  Completer<Map<String, dynamic>>? resend;

  void phoneCode({
    Object? seconds = 0,
    Object? next = const {'@type': 'authenticationCodeTypeSms'},
  }) => emit({
    '@type': 'updateAuthorizationState',
    'authorization_state': {
      '@type': 'authorizationStateWaitCode',
      'code_info': {
        '@type': 'authenticationCodeInfo',
        'type': {'@type': 'authenticationCodeTypeTelegramMessage', 'length': 5},
        'phone_number': phone,
        'next_type': next,
        'timeout': seconds,
      },
    },
  });

  void challenge(String type) => emit({
    '@type': 'updateAuthorizationState',
    'authorization_state': {
      '@type': 'authorizationStateWait$type',
      if (type == 'EmailCode')
        'code_info': {
          '@type': 'emailAddressAuthenticationCodeInfo',
          'email_address_pattern': 'f***@example.invalid',
          'length': 5,
        },
    },
  });

  @override
  Future<Map<String, dynamic>> send(
    Map<String, Object?> request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    switch (request['@type']) {
      case 'resendAuthenticationCode':
        resends.add(request);
        final held = resend;
        if (held != null) return held.future;
        return {'@type': 'ok'};
      case 'setAuthenticationEmailAddress':
        submitted.add(request);
        challenge('EmailCode');
        return {'@type': 'ok'};
      case 'checkAuthenticationEmailCode':
        submitted.add(request);
        final held = delivery;
        if (held != null) {
          await held.future;
        } else {
          challenge('Password');
        }
        return {'@type': 'ok'};
    }
    return super.send(request, timeout: timeout);
  }
}

class _Owner extends Fake implements MessengerController {
  _Owner(
    List<_Engine> engines, {
    bool multiple = false,
    Future<void> Function()? commitAlerts,
  }) {
    var next = 0;
    Object? settings;
    Map<String, Object?>? account = {
      'enabled': true,
      'dbKey': 'first',
      if (multiple) ...{
        'selectedSession': 'primary',
        'localSessions': [
          {'number': 2, 'id': '1' * 32, 'dbKey': 'second'},
        ],
      },
    };
    telegram = TelegramService(
      keys: const TelegramApiKeys(1, 'fixture'),
      probe: () => true,
      engineFactory: () => engines[next++],
      directory: () async {
        if (next >= engines.length) {
          throw StateError('Unexpected directory request');
        }
        return Directory('/fixture/unused');
      },
      bridgeOwner: () => profile,
      readAccount: () => account,
      writeAccount: (value) async => account = value,
      readMods: () => settings,
      writeMods: (_) {},
      showNotification: commitAlerts == null ? null : (_, _, _) async {},
      dismissNotification: commitAlerts == null ? null : (_) async {},
      commitNotificationSetting: commitAlerts == null
          ? null
          : (update, current) async {
              await commitAlerts();
              if (current()) settings = update(settings);
            },
    );
    addTearDown(telegram.dispose);
  }

  Object profile = Object();

  @override
  late final TelegramService telegram;

  @override
  IdentityRecord? get identity => null;

  @override
  void addListener(VoidCallback listener) => telegram.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      telegram.removeListener(listener);
}

Future<void> _show(WidgetTester tester, _Owner owner) async {
  await owner.telegram.start();
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: TelegramClientPanel(controller: owner),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  Finder control(String name) => find.byKey(ValueKey('telegram-$name'));
  final phone = control('phone-field');
  final submitPhone = control('phone-continue');
  final email = control('email-field');
  final submitEmail = control('email-continue');
  final emailCode = control('email-code-field');
  final submitEmailCode = control('email-code-continue');
  final code = control('code-field');
  final submitCode = control('code-continue');
  final password = control('password-field');
  final submitPassword = control('password-continue');
  final confirm = control('account-remove-confirm');
  final remove = control('account-remove');
  bool enabled(WidgetTester tester, Finder button) =>
      tester.widget<FilledButton>(button).onPressed != null;
  bool empty(WidgetTester tester, Finder field) =>
      tester.widget<TextField>(field).controller!.text.isEmpty;
  Future<void> startCode(WidgetTester tester, _Engine engine) async {
    await tester.enterText(phone, engine.phone);
    await tester.tap(submitPhone);
    await tester.pumpAndSettle();
    expect(code, findsOneWidget);
  }

  group('M30 keyboard sign-in', () {
    Future<void> enter(WidgetTester tester, Finder field, String value) async {
      await tester.enterText(field, value);
      expect(
        tester.widget<TextField>(field).textInputAction,
        TextInputAction.go,
      );
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
    }

    testWidgets('phone, code and password advance using the input action', (
      tester,
    ) async {
      final engine = _EmailEngine();
      await _show(tester, _Owner([engine]));
      expect(tester.widget<TextField>(phone).keyboardType, TextInputType.phone);
      await enter(tester, phone, engine.phone);
      final codeInput = tester.widget<TextField>(code).controller!;
      await enter(tester, code, engine.code);
      expect(codeInput.text, isEmpty);
      final secret = tester.widget<TextField>(password).controller!;
      await enter(tester, password, engine.password!);
      expect(secret.text, isEmpty);
      expect(control('signed-in'), findsOneWidget);
      for (final request in [
        'setAuthenticationPhoneNumber',
        'checkAuthenticationCode',
        'checkAuthenticationPassword',
      ]) {
        expect(engine.calls.where((name) => name == request), hasLength(1));
      }
    });

    testWidgets(
      'email and code use the same trimming and clearing as Continue',
      (tester) async {
        final engine = _EmailEngine();
        await _show(tester, _Owner([engine]));
        engine.challenge('EmailAddress');
        await tester.pumpAndSettle();
        final address = tester.widget<TextField>(email).controller!;
        await enter(tester, email, ' fixture@example.invalid ');
        expect(address.text, isEmpty);
        final codeInput = tester.widget<TextField>(emailCode).controller!;
        await enter(tester, emailCode, ' 12ABC ');
        expect(codeInput.text, isEmpty);
        expect(engine.submitted, [
          {
            '@type': 'setAuthenticationEmailAddress',
            'email_address': 'fixture@example.invalid',
          },
          {
            '@type': 'checkAuthenticationEmailCode',
            'code': {
              '@type': 'emailAddressAuthenticationCode',
              'code': '12ABC',
            },
          },
        ]);
        expect(password, findsOneWidget);
      },
    );

    testWidgets('old keyboard actions cannot submit a replacement challenge', (
      tester,
    ) async {
      final engine = _EmailEngine();
      await _show(tester, _Owner([engine]));
      engine.challenge('EmailCode');
      await tester.pumpAndSettle();
      final held = engine.delivery = Completer<void>();
      await tester.enterText(emailCode, '12345');
      final stale = tester.widget<TextField>(emailCode).onSubmitted!;
      final action = tester.widget<FilledButton>(submitEmailCode).onPressed!;
      stale('stale input');
      expect(engine.submitted, isEmpty);
      stale('12345');
      action();
      await tester.pump();
      expect(engine.submitted, hasLength(1));
      expect(tester.widget<TextField>(emailCode).onSubmitted, isNull);
      engine.challenge('EmailCode');
      await tester.pumpAndSettle();
      await tester.enterText(emailCode, '54321');
      stale('54321');
      held.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(emailCode).controller!.text, '54321');
      expect(engine.submitted, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
      stale('54321');
      expect(engine.submitted, hasLength(1));
    });
  });

  group('M30 switching sign-in methods', () {
    final change = control('back-to-phone');
    final cancel = control('cancel-phone');
    final qr = control('qr-login');
    for (final (step, field, submit) in [
      ('Code', code, submitCode),
      ('EmailAddress', email, submitEmail),
      ('EmailCode', emailCode, submitEmailCode),
      ('Password', password, submitPassword),
    ]) {
      testWidgets('a phone correction from $step discards the old controls', (
        tester,
      ) async {
        final engine = _EmailEngine();
        final owner = _Owner([engine]);
        await _show(tester, owner);
        engine.challenge(step);
        await tester.pumpAndSettle();
        final client = owner.telegram.client!;
        final revision = client.challengeRevision!;
        await expectLater(client.submitPhone(engine.phone), throwsStateError);
        await tester.enterText(field, 'discard');
        final prior = tester.widget<TextField>(field).controller!;
        final stale = tester.widget<FilledButton>(submit).onPressed!;
        final oldQr = tester.widget<TextButton>(qr).onPressed!;
        final start = engine.calls.length;
        await tester.tap(change);
        await tester.pumpAndSettle();
        expect(prior.text, isEmpty);
        expect(field, findsNothing);
        expect(empty(tester, phone), isTrue);
        stale();
        oldQr();
        await tester.enterText(phone, '+15550002');
        final oldPhone = tester.widget<FilledButton>(submitPhone).onPressed!;
        await tester.tap(cancel);
        await tester.pumpAndSettle();
        expect(empty(tester, field), isTrue);
        oldPhone();
        await tester.pumpAndSettle();
        expect(engine.calls, hasLength(start));
        expect(engine.submitted, isEmpty);
        await tester.tap(change);
        await tester.pumpAndSettle();
        expect(empty(tester, phone), isTrue);
        await startCode(tester, engine);
        expect(client.challengeRevision, isNot(revision));
        expect(engine.calls.skip(start), ['setAuthenticationPhoneNumber']);
        await expectLater(
          client.submitPhone(engine.phone, revision: revision),
          throwsStateError,
        );
      });

      testWidgets('QR login from $step clears the prior input', (tester) async {
        final engine = _EmailEngine();
        await _show(tester, _Owner([engine]));
        engine.challenge(step);
        await tester.pumpAndSettle();
        await tester.enterText(field, 'discard');
        final prior = tester.widget<TextField>(field).controller!;
        await tester.tap(qr);
        await tester.pumpAndSettle();
        expect(prior.text, isEmpty);
        expect(control('qr'), findsOneWidget);
        expect(
          engine.calls.where((op) => op == 'requestQrCodeAuthentication'),
          hasLength(1),
        );
      });
    }

    testWidgets('phone and code errors stay with their own field', (
      tester,
    ) async {
      final engine = _Engine();
      await _show(tester, _Owner([engine]));
      await startCode(tester, engine);
      await tester.enterText(code, 'wrong');
      await tester.tap(submitCode);
      await tester.pumpAndSettle();
      expect(find.text('PHONE_CODE_INVALID'), findsOneWidget);
      await tester.tap(change);
      await tester.pumpAndSettle();
      expect(control('auth-error'), findsNothing);
      await tester.enterText(phone, '12');
      await tester.tap(submitPhone);
      await tester.pumpAndSettle();
      expect(find.text('PHONE_NUMBER_INVALID'), findsOneWidget);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(code, findsOneWidget);
      expect(control('auth-error'), findsNothing);
    });

    testWidgets('pending verification blocks a retained phone action', (
      tester,
    ) async {
      final engine = _Engine();
      final owner = _Owner([engine]);
      await _show(tester, owner);
      await startCode(tester, engine);
      final client = owner.telegram.client!;
      final previous = tester.widget<TextButton>(change).onPressed!;
      final pending = engine.hold('checkAuthenticationCode');
      try {
        await tester.tap(submitCode);
        await tester.pump();
        previous();
        await tester.pump();
        expect(phone, findsNothing);
        expect(tester.widget<TextButton>(change).onPressed, isNull);
        await expectLater(
          client.submitPhone(engine.phone, revision: client.challengeRevision),
          throwsStateError,
        );
      } finally {
        pending.complete();
      }
      await tester.pumpAndSettle();
      expect(
        engine.calls.where((op) => op == 'setAuthenticationPhoneNumber'),
        hasLength(1),
      );
    });
  });

  group('M30 code replacement', () {
    final request = control('request-code');

    testWidgets('phone delivery waits for TDLib and needs one user request', (
      tester,
    ) async {
      final engine = _EmailEngine();
      final owner = _Owner([engine]);
      await _show(tester, owner);
      await startCode(tester, engine);
      expect(request, findsNothing);
      engine.phoneCode(seconds: 10);
      await tester.pumpAndSettle();
      final client = owner.telegram.client!;
      final revision = client.challengeRevision!;
      await expectLater(client.requestAnotherCode(revision), throwsStateError);
      final oldSubmit = tester.widget<FilledButton>(submitCode).onPressed!;
      await tester.enterText(code, 'first');
      await tester.pump(const Duration(seconds: 9));
      expect(request, findsNothing);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(engine.resends, isEmpty);
      final oldRequest = tester.widget<TextButton>(request).onPressed!;
      await tester.tap(request);
      await tester.pumpAndSettle();
      expect(owner.telegram.client!.challengeRevision, isNot(revision));
      await expectLater(client.requestAnotherCode(revision), throwsStateError);
      expect(empty(tester, code), isTrue);
      expect(request, findsNothing);
      await tester.enterText(code, engine.code);
      oldRequest();
      oldSubmit();
      await tester.pumpAndSettle();
      expect(engine.resends, [
        {
          '@type': 'resendAuthenticationCode',
          'reason': {'@type': 'resendCodeReasonUserRequest'},
        },
      ]);
      expect(engine.calls, isNot(contains('checkAuthenticationCode')));
      await tester.tap(submitCode);
      await tester.pumpAndSettle();
      expect(request, findsNothing);
      await tester.enterText(password, engine.password!);
      await tester.tap(submitPassword);
      await tester.pumpAndSettle();
      expect(owner.telegram.client!.bridgeLogin, isNotNull);
    });

    testWidgets('a replacement profile cannot reuse a retained request', (
      tester,
    ) async {
      final engine = _EmailEngine();
      final owner = _Owner([engine]);
      await _show(tester, owner);
      engine.phoneCode();
      await tester.pumpAndSettle();
      final client = owner.telegram.client!;
      final requestCode = tester.widget<TextButton>(request).onPressed!;
      owner.profile = Object();
      requestCode();
      await tester.pumpAndSettle();
      await expectLater(
        client.requestAnotherCode(client.challengeRevision!),
        throwsStateError,
      );
      expect(engine.resends, isEmpty);
    });

    testWidgets('late email reply cannot clear the new code or request again', (
      tester,
    ) async {
      final pending = Completer<Map<String, dynamic>>();
      final engine = _EmailEngine()..resend = pending;
      await _show(tester, _Owner([engine]));
      engine.challenge('EmailCode');
      await tester.pumpAndSettle();
      final old = tester.widget<TextButton>(request).onPressed!;
      old();
      old();
      await tester.pump();
      expect(engine.resends, hasLength(1));
      engine.challenge('EmailCode');
      await tester.pumpAndSettle();
      await tester.enterText(emailCode, 'replacement');
      pending.complete({'@type': 'ok'});
      await tester.pumpAndSettle();
      old();
      await tester.pumpAndSettle();
      expect(engine.resends, hasLength(1));
      expect(
        tester.widget<TextField>(emailCode).controller!.text,
        'replacement',
      );
      expect(tester.widget<TextButton>(request).onPressed, isNotNull);
    });

    testWidgets('superseded and malformed phone prompts cannot arm requests', (
      tester,
    ) async {
      final engine = _EmailEngine();
      await _show(tester, _Owner([engine]));
      engine.phoneCode(seconds: 3);
      await tester.pump();
      engine.phoneCode(next: null);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(request, findsNothing);
      for (final seconds in [-1, null, '0', 0x80000000]) {
        engine.phoneCode(seconds: seconds);
        await tester.pumpAndSettle();
        expect(request, findsNothing);
      }
      engine.phoneCode(next: {'@type': 'unknown'});
      await tester.pumpAndSettle();
      expect(request, findsNothing);
      expect(engine.resends, isEmpty);
    });

    testWidgets(
      'a known rejection permits retry but uncertain delivery does not',
      (tester) async {
        final engine = _EmailEngine();
        await _show(tester, _Owner([engine]));
        engine.phoneCode();
        await tester.pumpAndSettle();
        for (final error in [503, 0]) {
          engine.resend = Completer<Map<String, dynamic>>();
          await tester.tap(request);
          await tester.pump();
          engine.resend!.completeError(TdError(error, 'private fixture'));
          await tester.pumpAndSettle();
          expect(find.textContaining('private fixture'), findsNothing);
          expect(request, error == 0 ? findsNothing : findsOneWidget);
        }
        expect(engine.resends, hasLength(2));
        expect(enabled(tester, submitCode), isTrue);
      },
    );
  });

  testWidgets('M30 panel handles Telegram email and then two-step login', (
    tester,
  ) async {
    final engine = _EmailEngine();
    final owner = _Owner([engine]);
    await _show(tester, owner);
    engine.challenge('EmailAddress');
    await tester.pumpAndSettle();
    final address = tester.widget<TextField>(email);
    expect(address.keyboardType, TextInputType.emailAddress);
    expect(address.enableIMEPersonalizedLearning, isFalse);
    await tester.enterText(email, ' fixture@example.invalid ');
    await tester.tap(submitEmail);
    await tester.pumpAndSettle();
    expect(address.controller!.text, isEmpty);
    expect(email, findsNothing);
    final field = tester.widget<TextField>(emailCode);
    expect(field.obscureText, isTrue);
    expect(field.enableIMEPersonalizedLearning, isFalse);
    await tester.enterText(emailCode, ' 10203 ');
    await tester.tap(submitEmailCode);
    await tester.pumpAndSettle();
    expect(field.controller!.text, isEmpty);
    expect(engine.submitted, [
      {
        '@type': 'setAuthenticationEmailAddress',
        'email_address': 'fixture@example.invalid',
      },
      {
        '@type': 'checkAuthenticationEmailCode',
        'code': {'@type': 'emailAddressAuthenticationCode', 'code': '10203'},
      },
    ]);
    expect(password, findsOneWidget);
    expect(owner.telegram.client!.bridgeLogin, isNull);
    await tester.enterText(password, engine.password!);
    await tester.tap(submitPassword);
    await tester.pumpAndSettle();
    expect(control('signed-in'), findsOneWidget);
  });

  testWidgets(
    'M30 replacement email challenge retires its previous controls and pending reply',
    (tester) async {
      final engine = _EmailEngine();
      final owner = _Owner([engine]);
      await _show(tester, owner);
      engine.challenge('EmailCode');
      await tester.pumpAndSettle();
      final client = owner.telegram.client!;
      final first = client.challengeRevision!;
      final stale = tester.widget<FilledButton>(submitEmailCode).onPressed!;
      final held = engine.delivery = Completer<void>();
      await tester.enterText(emailCode, '12345');
      await tester.tap(submitEmailCode);
      await tester.pump();
      expect(enabled(tester, submitEmailCode), isFalse);
      expect(empty(tester, emailCode), isTrue);
      engine.challenge('EmailCode');
      await tester.pumpAndSettle();
      expect(enabled(tester, submitEmailCode), isTrue);
      await tester.enterText(emailCode, '23456');
      stale();
      await expectLater(
        client.submitEmailCode(first, '12345'),
        throwsStateError,
      );
      held.completeError(const TdError(400, 'EMAIL_CODE_INVALID'));
      await tester.pumpAndSettle();
      expect(client.authError, isNull);
      expect(empty(tester, emailCode), isFalse);
      expect(engine.submitted, hasLength(1));
      engine.challenge('EmailCode');
      await tester.pumpAndSettle();
      expect(empty(tester, emailCode), isTrue);
      expect(engine.submitted, hasLength(1));
    },
  );

  testWidgets(
    'M30 rejected email code never retains or renders a provider echo',
    (tester) async {
      final engine = _EmailEngine();
      final owner = _Owner([engine]);
      await _show(tester, owner);
      engine.challenge('EmailCode');
      await tester.pumpAndSettle();
      final held = engine.delivery = Completer<void>();
      await tester.enterText(emailCode, '87421');
      await tester.tap(submitEmailCode);
      await tester.pump();
      held.completeError(
        const TdError(400, 'Rejected 87421 for fixture@example.invalid'),
      );
      await tester.pumpAndSettle();
      expect(owner.telegram.client!.authError, isNull);
      expect(find.textContaining('87421'), findsNothing);
      expect(find.textContaining('fixture@example.invalid'), findsNothing);
      expect(empty(tester, emailCode), isTrue);
      expect(enabled(tester, submitEmailCode), isTrue);
      engine.delivery = null;
      await tester.enterText(emailCode, '01925');
      await tester.tap(submitEmailCode);
      await tester.pumpAndSettle();
      expect(password, findsOneWidget);
    },
  );

  testWidgets(
    'M30 panel advances to a new challenge before the previous reply and keeps the new submit locked',
    (tester) async {
      final engine = _Engine();
      final previous = engine.hold(
        'setAuthenticationPhoneNumber',
        advance: true,
      );
      final current = engine.hold('checkAuthenticationCode');
      await _show(tester, _Owner([engine]));
      await startCode(tester, engine);
      expect(enabled(tester, submitCode), isTrue);
      await tester.enterText(code, engine.code);
      final submit = tester.widget<FilledButton>(submitCode).onPressed!;
      submit();
      submit();
      await tester.pumpAndSettle();
      expect(
        engine.calls.where((op) => op == 'checkAuthenticationCode'),
        hasLength(1),
      );
      expect(empty(tester, code), isTrue);
      previous.completeError(StateError('superseded'));
      await tester.pumpAndSettle();
      expect(find.textContaining('superseded'), findsNothing);
      expect(enabled(tester, submitCode), isFalse);
      current.completeError(const TdError(400, 'PHONE_CODE_INVALID'));
      await tester.pumpAndSettle();
      expect(enabled(tester, submitCode), isTrue);
      expect(find.textContaining('PHONE_CODE_INVALID'), findsOneWidget);
      expect(empty(tester, code), isTrue);
    },
  );

  testWidgets(
    'M30 panel clears rejected codes and passwords and allows a fresh retry',
    (tester) async {
      final engine = _Engine(password: 'fixture');
      await _show(tester, _Owner([engine]));
      await startCode(tester, engine);
      await tester.enterText(code, 'bad');
      await tester.tap(submitCode);
      await tester.pumpAndSettle();
      expect(find.textContaining('PHONE_CODE_INVALID'), findsOneWidget);
      expect(empty(tester, code), isTrue);
      await tester.enterText(code, engine.code);
      await tester.tap(submitCode);
      await tester.pumpAndSettle();
      expect(password, findsOneWidget);
      expect(tester.widget<TextField>(password).obscureText, isTrue);
      await tester.enterText(password, 'bad');
      await tester.tap(submitPassword);
      await tester.pumpAndSettle();
      expect(find.textContaining('PASSWORD_HASH_INVALID'), findsOneWidget);
      expect(empty(tester, password), isTrue);
      await tester.enterText(password, engine.password!);
      await tester.tap(submitPassword);
      await tester.pumpAndSettle();
      expect(control('signed-in'), findsOneWidget);
      expect(control('auth-error'), findsNothing);
    },
  );

  testWidgets(
    'M30 panel ignores retained code controls after a QR round trip',
    (tester) async {
      final engine = _Engine();
      await _show(tester, _Owner([engine]));
      await startCode(tester, engine);
      final old = tester.widget<FilledButton>(submitCode).onPressed!;
      await tester.enterText(code, 'first');
      await tester.tap(control('qr-login'));
      await tester.pumpAndSettle();
      await tester.tap(control('back-to-phone'));
      await tester.pumpAndSettle();
      await startCode(tester, engine);
      expect(empty(tester, code), isTrue);
      await tester.enterText(code, engine.code);
      old();
      await tester.pumpAndSettle();
      expect(engine.calls, isNot(contains('checkAuthenticationCode')));
      expect(empty(tester, code), isFalse);
      await tester.tap(submitCode);
      await tester.pumpAndSettle();
      expect(control('signed-in'), findsOneWidget);
    },
  );

  testWidgets('M30 panel can switch accounts during a stalled code request', (
    tester,
  ) async {
    final closing = Completer<void>();
    final a = _Engine()..releaseClose = closing;
    final b = _Engine();
    final pending = a.hold('checkAuthenticationCode');
    final owner = _Owner([a, b], multiple: true);
    await _show(tester, owner);
    await startCode(tester, a);
    await tester.enterText(code, a.code);
    await tester.tap(submitCode);
    await tester.pump();
    expect(
      a.calls.where((op) => op == 'checkAuthenticationCode'),
      hasLength(1),
    );
    expect(pending.isCompleted, isFalse);
    expect(enabled(tester, submitCode), isFalse);
    final second = control('account-2');
    expect(tester.widget<ChoiceChip>(second).onSelected, isNotNull);
    await tester.tap(second);
    await tester.pump();
    expect(owner.telegram.client, isNull);
    // Cancelling the broadcast subscription resumes on Dart's root microtask
    // queue. A fake frame alone cannot drive that step of TelegramClient.close.
    await tester.runAsync(() => Future<void>.microtask(() {}));
    await tester.pump();
    expect(a.calls.last, 'close');
    expect(a.closed, isFalse);
    expect(b.calls, isEmpty);
    expect(owner.telegram.accounts.first.selected, isTrue);
    expect(pending.isCompleted, isFalse);
    closing.complete();
    await tester.pumpAndSettle();
    expect(a.closed, isTrue);
    expect(owner.telegram.client!.engine, same(b));
    expect(pending.isCompleted, isFalse);
    expect(tester.widget<ChoiceChip>(second).selected, isTrue);
    await startCode(tester, b);
    await tester.enterText(code, b.code);
    pending.completeError(StateError('earlier request'));
    await tester.pumpAndSettle();
    expect(find.textContaining('earlier request'), findsNothing);
    expect(empty(tester, code), isFalse);
    await tester.tap(submitCode);
    await tester.pumpAndSettle();
    expect(owner.telegram.client!.engine, same(b));
    expect(owner.telegram.client!.bridgeLogin, isNotNull);
  });

  testWidgets(
    'M30 panel retires pending sign-in and typed values on profile change',
    (tester) async {
      final engine = _Engine();
      final replacement = _Engine();
      final owner = _Owner([engine, replacement]);
      final pending = engine.hold('setAuthenticationPhoneNumber');
      await _show(tester, owner);
      final stale = tester.widget<FilledButton>(submitPhone).onPressed!;
      await tester.enterText(phone, engine.phone);
      await tester.tap(submitPhone);
      await tester.pump();
      expect(enabled(tester, submitPhone), isFalse);
      owner.profile = Object();
      owner.telegram.client!.refresh();
      await tester.pumpAndSettle();
      expect(phone, findsNothing);
      expect(submitPhone, findsNothing);
      await tester.tap(control('account-resume'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.microtask(() {}));
      await tester.pumpAndSettle();
      expect(owner.telegram.client?.engine, same(replacement));
      expect(empty(tester, phone), isTrue);
      expect(enabled(tester, submitPhone), isTrue);
      await tester.enterText(phone, replacement.phone);
      stale();
      pending.completeError(StateError('previous profile'));
      await tester.pumpAndSettle();
      expect(empty(tester, phone), isFalse);
      expect(
        replacement.calls,
        isNot(contains('setAuthenticationPhoneNumber')),
      );
      expect(find.textContaining('previous profile'), findsNothing);
    },
  );

  testWidgets(
    'M30 retired QR cannot expose a prior profile or accept a phone',
    (tester) async {
      final engine = _Engine();
      final owner = _Owner([engine]);
      await _show(tester, owner);
      final client = owner.telegram.client!;
      await tester.tap(control('qr-login'));
      await tester.pumpAndSettle();
      expect(control('qr'), findsOneWidget);
      owner.profile = Object();
      client.refresh();
      await tester.pumpAndSettle();
      expect(control('qr'), findsNothing);
      expect(control('account-resume'), findsOneWidget);
      await expectLater(client.submitPhone(engine.phone), throwsStateError);
      expect(engine.calls, isNot(contains('setAuthenticationPhoneNumber')));
    },
  );

  testWidgets(
    'M30 one current sign-in step owns TDLib until the prompt changes',
    (tester) async {
      final engine = _Engine();
      final owner = _Owner([engine]);
      await _show(tester, owner);
      final client = owner.telegram.client!;
      final pending = engine.hold('setAuthenticationPhoneNumber');
      final sending = client.submitPhone(engine.phone);
      try {
        await expectLater(client.submitPhone(engine.phone), throwsStateError);
        await expectLater(client.requestQrLogin(), throwsStateError);
      } finally {
        pending.complete();
        await sending;
      }
      expect(
        engine.calls.where((op) => op == 'setAuthenticationPhoneNumber'),
        hasLength(1),
      );
      await expectLater(client.submitCode(engine.code), throwsStateError);
      await expectLater(client.submitPassword('unused'), throwsStateError);
      expect(engine.calls, isNot(contains('checkAuthenticationCode')));
      expect(engine.calls, isNot(contains('checkAuthenticationPassword')));
      await client.submitPhone(engine.phone);
      await tester.pumpAndSettle();
      expect(code, findsOneWidget);
      final revision = client.challengeRevision!;
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateWaitCode'},
      });
      await tester.pumpAndSettle();
      await expectLater(
        client.submitCode(engine.code, revision: revision),
        throwsStateError,
      );
      expect(engine.calls, isNot(contains('checkAuthenticationCode')));
      await client.submitCode(engine.code, revision: client.challengeRevision);
      await tester.pumpAndSettle();
      expect(client.bridgeLogin, isNotNull);
      await expectLater(client.submitPhone(engine.phone), throwsStateError);
      await expectLater(client.requestQrLogin(), throwsStateError);
    },
  );

  testWidgets(
    'M30 only a complete Telegram login link can be shown as a QR code',
    (tester) async {
      final engine = _Engine();
      final owner = _Owner([engine]);
      await _show(tester, owner);
      for (final link in [
        'https://example.invalid/',
        'tg://login?token=',
        'tg://login?token=one&token=two',
        'tg://login?token=${'x' * 513}',
      ]) {
        engine.emit({
          '@type': 'updateAuthorizationState',
          'authorization_state': {
            '@type': 'authorizationStateWaitOtherDeviceConfirmation',
            'link': link,
          },
        });
        await tester.pumpAndSettle();
        expect(owner.telegram.client!.qrLink, isNull);
        expect(control('qr'), findsNothing);
        expect(phone, findsOneWidget);
      }
      await tester.tap(control('qr-login'));
      await tester.pumpAndSettle();
      expect(control('qr'), findsOneWidget);
    },
  );

  testWidgets(
    'M30 notification permission saves before enabling and reports failed changes without paths',
    (tester) async {
      final gate = Completer<void>();
      var fail = false;
      final owner = _Owner(
        [_Engine(loggedIn: true)],
        commitAlerts: () async {
          await gate.future;
          if (fail) throw const FileSystemException('private path detail');
        },
      );
      await _show(tester, owner);
      final alerts = control('notifications');
      SwitchListTile button() => tester.widget<SwitchListTile>(alerts);
      final labels = AppLocalizations.of(tester.element(alerts));
      button().onChanged!(true);
      await tester.pump();
      expect(button().value, isFalse);
      expect(button().onChanged, isNull);
      gate.complete();
      await tester.pumpAndSettle();
      expect(button().value, isTrue);
      fail = true;
      button().onChanged!(false);
      await tester.pumpAndSettle();
      expect(button().value, isTrue);
      expect(find.textContaining(labels.settingsActionFailed), findsOneWidget);
      expect(find.textContaining('private path detail'), findsNothing);
      fail = false;
      button().onChanged!(false);
      await tester.pumpAndSettle();
      expect(button().value, isFalse);
      expect(find.textContaining(labels.settingsActionFailed), findsNothing);
    },
  );

  testWidgets(
    'M30 panel cannot reuse relay or account controls after the same client relogs',
    (tester) async {
      final engine = _Engine(loggedIn: true);
      final owner = _Owner([engine]);
      await _show(tester, owner);
      final relay = control('relay-saved');
      final oldRelay = tester.widget<SwitchListTile>(relay).onChanged!;
      final oldAdd = tester
          .widget<ActionChip>(control('account-add'))
          .onPressed!;
      final oldSwitch = tester
          .widget<SwitchListTile>(control('client-switch'))
          .onChanged!;
      final original = owner.telegram.client!.bridgeLogin;
      engine.emit({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateReady'},
      });
      await tester.pumpAndSettle();
      expect(owner.telegram.client!.bridgeLogin, isNot(same(original)));
      oldRelay(true);
      oldSwitch(false);
      oldAdd();
      await tester.pumpAndSettle();
      expect(owner.telegram.bridge.savedMessages, isFalse);
      expect(engine.calls, isNot(contains('logOut')));
      expect(owner.telegram.accounts, hasLength(1));
      await tester.tap(relay);
      await tester.pumpAndSettle();
      expect(owner.telegram.bridge.savedMessages, isTrue);
    },
  );

  testWidgets('M30 panel lets a failed logout retry the original account', (
    tester,
  ) async {
    final engine = _Engine(loggedIn: true);
    final owner = _Owner([engine]);
    await _show(tester, owner);
    final original = owner.telegram.client!;
    tester.widget<SwitchListTile>(control('client-switch')).onChanged!(false);
    await tester.pumpAndSettle();
    expect(confirm, findsOneWidget);
    await tester.tap(control('account-cancel'));
    await tester.pumpAndSettle();
    expect(engine.calls, isNot(contains('logOut')));
    expect(owner.telegram.client, same(original));
    for (var attempt = 1; attempt <= 2; attempt++) {
      tester.widget<SwitchListTile>(control('client-switch')).onChanged!(false);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(engine.calls.where((op) => op == 'logOut'), hasLength(attempt));
      expect(find.textContaining('sign-out failed'), findsOneWidget);
      expect(owner.telegram.enabled, isTrue);
      expect(owner.telegram.accounts, hasLength(1));
    }
  });

  for (final action in ['add', '2', 'remove']) {
    testWidgets('M30 changing a draft cancels account $action', (tester) async {
      final engine = _Engine(loggedIn: true)..addChat(10, 'Chat');
      final owner = _Owner([engine], multiple: true);
      await _show(tester, owner);
      final client = owner.telegram.client!;
      final login = client.bridgeLogin!;
      final draft = client.saveDraft(login, 10, 'Private text')!;
      await tester.tap(control('account-$action'));
      await tester.pumpAndSettle();
      expect(find.text('Private text'), findsNothing);
      expect(client.draftOf(10), same(draft));
      final replacement = client.saveDraft(login, 10, 'Replacement')!;
      await tester.tap(
        action == 'remove' ? confirm : control('discard-before-switch'),
      );
      await tester.pumpAndSettle();
      expect(owner.telegram.client, same(client));
      expect(client.bridgeLogin, same(login));
      expect(client.draftOf(10), same(replacement));
      expect(engine.calls, isNot(contains('logOut')));
      expect(engine.calls, isNot(contains('close')));
    });
  }

  testWidgets('M30 panel confirms removal only for the selected login', (
    tester,
  ) async {
    final engine = _Engine(loggedIn: true);
    final owner = _Owner([engine], multiple: true);
    await _show(tester, owner);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(engine.calls.where((op) => op == 'logOut'), hasLength(1));
    expect(find.textContaining('sign-out failed'), findsOneWidget);
    expect(owner.telegram.accounts, hasLength(2));
    expect(tester.widget<TextButton>(remove).onPressed, isNotNull);
  });

  for (final change in ['cancel', 'replace', 'close', 'relogin']) {
    testWidgets('M30 panel discards removal on settings $change', (
      tester,
    ) async {
      final engine = _Engine(loggedIn: true);
      final owner = _Owner([engine], multiple: true);
      await _show(tester, owner);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(confirm, findsOneWidget);
      final stale = tester.widget<FilledButton>(confirm).onPressed!;
      switch (change) {
        case 'cancel':
          await tester.tap(find.text('Cancel'));
        case 'replace':
          await _show(
            tester,
            _Owner([_Engine(loggedIn: true)], multiple: true),
          );
        case 'close':
          await tester.pumpWidget(
            const MaterialApp(home: Scaffold(body: Text('Closed'))),
          );
        case 'relogin':
          engine.emit({
            '@type': 'updateAuthorizationState',
            'authorization_state': {'@type': 'authorizationStateReady'},
          });
      }
      await tester.pumpAndSettle();
      expect(confirm, findsNothing);
      stale();
      await tester.pumpAndSettle();
      expect(engine.calls, isNot(contains('logOut')));
      expect(owner.telegram.accounts, hasLength(2));
    });
  }
}

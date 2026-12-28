import 'dart:async';

import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/ui/matrix_verification_dialog.dart';
import 'package:conest/src/ui/matrix_verification_requests.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

const _alice = '@alice:fake.test';
const _bob = '@bob:fake.test';

class _Native extends FakeMatrixNative {
  _Native() : super(FakeMatrixHub());

  final answers = <(String, String, String)>[];
  Completer<Map<String, dynamic>>? accepting;

  void ask({String user = _alice, String flow = 'flow'}) => emit({
    'type': 'verification_request',
    'userId': user,
    'flowId': flow,
    'fromDevice': 'fixture',
  });

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'verification_accept' || op == 'verification_cancel') {
      answers.add((
        op,
        parameters['userId'] as String,
        parameters['flowId'] as String,
      ));
    }
    if (op == 'verification_accept' && accepting != null) {
      return accepting!.future;
    }
    return super.request(op, parameters, timeout);
  }
}

Future<void> _login(MatrixClientService client) => client.signInWithPassword(
  homeserver: 'https://matrix.test',
  user: 'alice',
  password: 'fixture',
);

Future<MatrixClientService> _client(_Native native) async {
  final client = MatrixClientService(
    api: native,
    store: () async => (path: '/store', passphrase: 'fixture'),
    onSession: (_) async {},
  );
  addTearDown(client.dispose);
  await _login(client);
  return client;
}

Future<MatrixVerificationRequests> _show(
  WidgetTester tester,
  MatrixClientService client,
) async {
  await tester.pumpWidget(
    const MaterialApp(home: Scaffold(body: Text('Home'))),
  );
  final requests = MatrixVerificationRequests(tester.element(find.text('Home')))
    ..bind(client);
  addTearDown(requests.dispose);
  return requests;
}

void main() {
  final prompt = find.text('Verification request');
  final verify = find.widgetWithText(FilledButton, 'Verify');
  final ignore = find.widgetWithText(TextButton, 'Ignore');
  final comparison = find.byType(MatrixVerificationDialog);

  testWidgets(
    'Matrix verification requests resume after sign-in and retire on logout',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      await client.signOut(force: true);
      await _show(tester, client);
      native.ask();
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      await _login(client);
      native.ask();
      await tester.pumpAndSettle();
      expect(prompt, findsOneWidget);
      await client.signOut(force: true);
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(native.answers, isEmpty);
    },
  );

  testWidgets(
    'Matrix verification requests retain only the last 64 sender and flow pairs',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      await _show(tester, client);
      const step = Duration(milliseconds: 300);
      for (var index = 0; index < 65; index++) {
        native.ask(flow: 'f$index');
        await tester.pumpAndSettle(step);
        Navigator.of(tester.element(prompt)).pop(false);
        await tester.pumpAndSettle(step);
      }
      native.ask(flow: 'f1');
      await tester.pumpAndSettle(step);
      expect(prompt, findsNothing);
      native.ask(flow: 'f0');
      await tester.pumpAndSettle(step);
      expect(prompt, findsOneWidget);
      await tester.tap(ignore);
      await tester.pumpAndSettle(step);
      expect(native.answers, hasLength(66));
    },
  );

  testWidgets(
    'Matrix verification requests deduplicate only matching user and flow for one login',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      final requests = await _show(tester, client);
      native.ask();
      native.ask();
      await tester.pumpAndSettle();
      expect(prompt, findsOneWidget);
      expect(
        find.textContaining('Your Matrix session fixture'),
        findsOneWidget,
      );
      await tester.tap(ignore);
      await tester.pumpAndSettle();
      requests.bind(client);
      await client.refreshRooms();
      native.ask();
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      native.ask(user: _bob);
      await tester.pumpAndSettle();
      expect(find.textContaining(_bob), findsOneWidget);
      await tester.tap(ignore);
      await tester.pumpAndSettle();
      await _login(client);
      native.ask();
      await tester.pumpAndSettle();
      expect(prompt, findsOneWidget);
      await tester.tap(ignore);
      await tester.pumpAndSettle();
      expect(native.answers, [
        ('verification_cancel', _alice, 'flow'),
        ('verification_cancel', _bob, 'flow'),
        ('verification_cancel', _alice, 'flow'),
      ]);
    },
  );

  for (final accept in [false, true]) {
    testWidgets(
      'Matrix verification requests drop a queued response on client replacement, accept=$accept',
      (tester) async {
        final first = _Native();
        final second = _Native();
        final a = await _client(first);
        final b = await _client(second);
        final requests = await _show(tester, a);
        first.ask();
        await tester.pumpAndSettle();
        final act = accept
            ? tester.widget<FilledButton>(verify).onPressed!
            : tester.widget<TextButton>(ignore).onPressed!;
        // Pop synchronously, then replace the account before the async answer runs.
        act();
        requests.bind(b);
        first.ask(flow: 'stale');
        second.ask();
        await tester.pumpAndSettle();
        expect(prompt, findsOneWidget);
        expect(first.answers, isEmpty);
        expect(second.answers, isEmpty);
        act();
        await tester.pumpAndSettle();
        expect(prompt, findsOneWidget);
        await tester.tap(ignore);
        await tester.pumpAndSettle();
        expect(second.answers.single, ('verification_cancel', _alice, 'flow'));
      },
    );
  }

  for (final failure in [false, true]) {
    testWidgets(
      'Matrix verification requests isolate an older accept across same-ID relogin, failure=$failure',
      (tester) async {
        final native = _Native();
        final client = await _client(native);
        await _show(tester, client);
        native.accepting = Completer<Map<String, dynamic>>();
        native.ask();
        await tester.pumpAndSettle();
        await tester.tap(verify);
        await tester.pumpAndSettle();
        expect(native.answers.single, ('verification_accept', _alice, 'flow'));
        await _login(client);
        native.ask();
        await tester.pumpAndSettle();
        expect(prompt, findsOneWidget);
        if (failure) {
          native.accepting!.completeError(StateError('superseded'));
        } else {
          native.accepting!.complete({});
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(comparison, findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        // The old finally must not release the new prompt's busy state.
        native.ask(user: _bob, flow: 'other');
        await tester.pumpAndSettle();
        expect(prompt, findsOneWidget);
        expect(find.textContaining(_bob), findsNothing);
        await tester.tap(ignore);
        await tester.pumpAndSettle();
        expect(prompt, findsNothing);
        expect(native.answers.last, ('verification_cancel', _alice, 'flow'));
      },
    );
  }

  testWidgets(
    'Matrix verification requests clean up only their own prompt on disposal',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      final requests = await _show(tester, client);
      native.ask();
      await tester.pumpAndSettle();
      final oldTap = tester.widget<TextButton>(ignore).onPressed!;
      unawaited(
        showDialog<void>(
          context: tester.element(prompt),
          builder: (_) => const AlertDialog(title: Text('Unrelated')),
        ),
      );
      await tester.pumpAndSettle();
      oldTap();
      requests.dispose();
      requests.bind(client);
      native.ask(flow: 'next');
      await tester.pumpAndSettle();
      expect(find.text('Unrelated'), findsOneWidget);
      Navigator.of(tester.element(find.text('Unrelated'))).pop();
      await tester.pumpAndSettle();
      expect(prompt, findsNothing);
      expect(native.answers, isEmpty);
    },
  );

  for (final replace in [false, true]) {
    testWidgets(
      'Matrix verification requests cancel an active comparison only for a user dismissal, replace=$replace',
      (tester) async {
        final native = _Native();
        final client = await _client(native);
        final other = _Native();
        final replacement = await _client(other);
        final requests = await _show(tester, client);
        native.ask(user: _bob);
        await tester.pumpAndSettle();
        await tester.tap(verify);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(comparison, findsOneWidget);
        final dialog = tester.widget<MatrixVerificationDialog>(comparison);
        expect(dialog.expectedSession, same(client.sessionIncarnation));
        expect(dialog.userId, _bob);
        expect(dialog.weStarted, isFalse);
        if (replace) {
          requests.bind(replacement);
        } else {
          await tester.tap(find.text('Cancel'));
        }
        await tester.pumpAndSettle();
        expect(comparison, findsNothing);
        expect(client.signedIn, isTrue);
        expect(native.answers, [
          ('verification_accept', _bob, 'flow'),
          if (!replace) ('verification_cancel', _bob, 'flow'),
        ]);
        expect(other.answers, isEmpty);
      },
    );
  }

  testWidgets(
    'Matrix verification requests report a current error and accept the next flow',
    (tester) async {
      final native = _Native();
      final client = await _client(native);
      await _show(tester, client);
      native.accepting = Completer<Map<String, dynamic>>();
      native.ask();
      await tester.pumpAndSettle();
      await tester.tap(verify);
      await tester.pump();
      native.accepting!.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      expect(find.textContaining('offline'), findsOneWidget);
      native.ask(flow: 'new');
      await tester.pumpAndSettle();
      expect(prompt, findsOneWidget);
      await tester.tap(ignore);
      await tester.pumpAndSettle();
      expect(native.answers.last, ('verification_cancel', _alice, 'new'));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/matrix_carrier.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/matrix_account_panel.dart';
import 'package:conest/src/ui/matrix_verification_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

class _Native extends FakeMatrixNative {
  _Native() : super(FakeMatrixHub());

  final _held = <String, Completer<Map<String, dynamic>>>{};
  Completer<Map<String, dynamic>> hold(String operation) =>
      _held[operation] = Completer<Map<String, dynamic>>();

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    final held = _held.remove(op);
    if (held != null) {
      ops.add(op);
      return held.future;
    }
    if (op == 'logout') {
      ops.add(op);
      throw StateError('offline');
    }
    return super.request(op, parameters, timeout);
  }
}

class _Controller extends Fake
    with ChangeNotifier
    implements MessengerController {
  _Controller([MatrixClientService? client]) {
    attach(client);
    addTearDown(dispose);
  }

  @override
  MatrixClientService? matrixClient;
  Object _binding = Object();
  int signOuts = 0;
  int forced = 0;
  int launches = 0;
  int cancelled = 0;
  Completer<void>? passwordRequest;
  final browserRequest = Completer<void>();
  late Future<void> Function(Uri) open;
  bool get observed => hasListeners;

  void attach(MatrixClientService? client) {
    matrixClient?.removeListener(notifyListeners);
    matrixClient = client;
    client?.addListener(notifyListeners);
    _binding = Object();
    notifyListeners();
  }

  @override
  void dispose() {
    matrixClient?.removeListener(notifyListeners);
    super.dispose();
  }

  @override
  bool get conestActive => true;

  @override
  bool get matrixShowMembership => false;

  @override
  bool Function() matrixAccountGuard() {
    final binding = _binding;
    return () => identical(_binding, binding);
  }

  @override
  MatrixCarrierStatus? get matrixStatus => matrixClient != null
      ? null
      : const MatrixCarrierStatus(
          signedIn: true,
          syncing: false,
          userId: '@test:example.test',
        );

  @override
  Future<void> signOutOfMatrix({bool force = false}) async {
    signOuts++;
    if (force) forced++;
    await matrixClient?.signOut(force: force);
  }

  @override
  Future<void> signInToMatrix({
    String homeserver = '',
    required String user,
    required String password,
  }) async {
    await passwordRequest?.future;
  }

  @override
  Future<void> signInToMatrixWithBrowser({
    String homeserver = '',
    String user = '',
    required Future<void> Function(Uri url) openUrl,
  }) {
    open = openUrl;
    return browserRequest.future;
  }

  @override
  Future<void> openExternalUrl(Uri url) async {
    launches++;
  }

  @override
  void cancelMatrixBrowserSignIn() {
    cancelled++;
  }
}

MatrixClientService _client([_Native? native]) {
  final client = MatrixClientService(
    api: native ?? _Native(),
    store: () async => (path: '/store', passphrase: 'fixture'),
    onSession: (_) async {},
  );
  addTearDown(client.dispose);
  return client;
}

Future<void> _login(MatrixClientService client) => client.signInWithPassword(
  homeserver: 'https://matrix.test',
  user: 'alice',
  password: 'fixture',
);

Future<void> _show(WidgetTester tester, _Controller controller) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: MatrixAccountPanel(controller: controller),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final signOut = find.widgetWithText(TextButton, 'Sign out');
  final force = find.widgetWithText(FilledButton, 'Sign out here');
  Finder field(String label) => find.byWidgetPredicate(
    (widget) => widget is TextField && widget.decoration?.labelText == label,
  );
  final user = field('Matrix user');
  final server = field('Homeserver (optional)');
  final password = field('Password');
  bool empty(WidgetTester tester, Finder field) =>
      tester.widget<TextField>(field).controller!.text.isEmpty;

  testWidgets(
    'Matrix account lifetime permits retry and local sign-out for the same login',
    (tester) async {
      final native = _Native();
      final client = _client(native);
      await _login(client);
      final owner = _Controller(client);
      await _show(tester, owner);
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep signed in'));
      await tester.pumpAndSettle();
      expect(client.signedIn, isTrue);
      expect(owner.forced, 0);
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      await client.refreshRooms();
      await tester.pump();
      await tester.tap(force);
      await tester.pumpAndSettle();
      expect(native.ops.where((op) => op == 'logout'), hasLength(2));
      expect(native.ops.where((op) => op == 'forget'), hasLength(1));
      expect(client.signedIn, isFalse);
      expect(empty(tester, password), isTrue);
    },
  );

  testWidgets(
    'Matrix account lifetime rejects a stale sign-out during same-ID relogin',
    (tester) async {
      final client = _client();
      await _login(client);
      final owner = _Controller(client);
      await _show(tester, owner);
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      final confirm = tester.widget<FilledButton>(force).onPressed!;
      await _login(client);
      confirm();
      await tester.pumpAndSettle();
      expect(client.signedIn, isTrue);
      expect(owner.forced, 0);
      expect(force, findsNothing);
      expect(signOut, findsOneWidget);
    },
  );

  testWidgets(
    'Matrix account lifetime removes only its own dialog on controller replacement',
    (tester) async {
      final first = _Controller(_client());
      final second = _Controller(_client());
      await _login(first.matrixClient!);
      await _login(second.matrixClient!);
      await _show(tester, first);
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      expect(force, findsOneWidget);
      final context = tester.element(force);
      unawaited(
        showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(title: Text('Other prompt')),
        ),
      );
      await tester.pumpAndSettle();
      await _show(tester, second);
      expect(find.text('Other prompt'), findsOneWidget);
      Navigator.of(tester.element(find.text('Other prompt'))).pop();
      await tester.pumpAndSettle();
      expect(force, findsNothing);
      expect(second.signOuts, 0);
      expect(first.observed, isFalse);
      expect(second.observed, isTrue);
    },
  );

  testWidgets(
    'Matrix account lifetime rejects stale carrier actions with unchanged user ID',
    (tester) async {
      final owner = _Controller();
      await _show(tester, owner);
      final oldTap = tester.widget<TextButton>(signOut).onPressed!;
      owner.attach(null);
      oldTap();
      await tester.pumpAndSettle();
      expect(owner.signOuts, 0);
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      expect(owner.signOuts, 1);
    },
  );

  testWidgets(
    'Matrix account lifetime separates user and homeserver edits from an entered password',
    (tester) async {
      final client = _client();
      final owner = _Controller(client);
      await _show(tester, owner);
      await tester.enterText(user, 'alice');
      await tester.enterText(server, 'one.test');
      await tester.enterText(password, 'fixture');
      owner.notifyListeners();
      await tester.pump();
      expect(empty(tester, password), isFalse);
      await tester.enterText(server, 'two.test');
      expect(empty(tester, password), isTrue);
      await tester.enterText(password, 'fixture');
      await tester.enterText(user, 'bob');
      expect(empty(tester, password), isTrue);
      await tester.enterText(password, 'fixture');
      await _login(client);
      await tester.pumpAndSettle();
      await client.signOut(force: true);
      await tester.pumpAndSettle();
      for (final finder in [user, server, password]) {
        expect(empty(tester, finder), isTrue);
      }
    },
  );

  testWidgets(
    'Matrix account lifetime ignores late password failures and preserves the new form',
    (tester) async {
      final a = _client();
      final b = _client();
      final owner = _Controller(a)..passwordRequest = Completer<void>();
      await _show(tester, owner);
      await tester.enterText(user, 'alice');
      await tester.enterText(server, 'one.test');
      await tester.enterText(password, 'fixture');
      await tester.tap(find.text('Sign in to Matrix'));
      await tester.pump();
      expect(tester.widget<TextField>(password).enabled, isFalse);
      owner.attach(b);
      await tester.pumpAndSettle();
      for (final finder in [user, server, password]) {
        expect(empty(tester, finder), isTrue);
      }
      await tester.enterText(password, 'new fixture');
      owner.passwordRequest!.completeError(StateError('superseded'));
      await tester.pumpAndSettle();
      expect(find.textContaining('superseded'), findsNothing);
      expect(empty(tester, password), isFalse);
    },
  );

  testWidgets(
    'Matrix account lifetime drops browser links, launches and cancel after replacement',
    (tester) async {
      final a = _client();
      final b = _client();
      final owner = _Controller(a);
      await _show(tester, owner);
      await tester.tap(find.text('Sign in with browser'));
      await tester.pump();
      final open = owner.open;
      final page = Uri.parse('https://signin.example.test/');
      await open(page);
      await tester.pumpAndSettle();
      final cancel = tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
          .onPressed!;
      expect(find.text('Copy link'), findsOneWidget);
      owner.attach(b);
      await tester.pumpAndSettle();
      cancel();
      await open(page);
      owner.browserRequest.complete();
      await tester.pumpAndSettle();
      expect(owner.launches, 1);
      expect(owner.cancelled, 0);
      expect(find.text('Copy link'), findsNothing);
    },
  );

  for (final (label, operation) in [
    ('Set up recovery', 'recovery_state'),
    ('Set up recovery', 'enable_recovery'),
    ('Verify with another session', 'verify_own_session'),
  ]) {
    testWidgets(
      'Matrix account lifetime ignores delayed $operation after a fresh login',
      (tester) async {
        final native = _Native();
        final client = _client(native);
        await _login(client);
        final owner = _Controller(client);
        await _show(tester, owner);
        final request = native.hold(operation);
        await tester.tap(find.text(label));
        await tester.pump();
        expect(native.ops, contains(operation));
        await _login(client);
        request.complete({
          'recovery': 'Disabled',
          'recoveryKey': 'fixture',
          'flowId': 'fixture',
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        if (operation == 'recovery_state') {
          expect(native.ops, isNot(contains('enable_recovery')));
        }
        expect(find.byType(MatrixVerificationDialog), findsNothing);
        expect(find.byType(SelectableText), findsNothing);
        expect(find.byType(AlertDialog), findsNothing);
      },
    );
  }

  testWidgets(
    'Matrix account lifetime retires a recovery prompt before a late unlock',
    (tester) async {
      final native = _Native();
      final client = _client(native);
      await _login(client);
      final owner = _Controller(client);
      await _show(tester, owner);
      await tester.tap(find.text('Enter recovery key'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'fixture');
      final unlock = tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Unlock'))
          .onPressed!;
      await _login(client);
      unlock();
      await tester.pumpAndSettle();
      expect(native.ops, isNot(contains('recover')));
      expect(find.byType(AlertDialog), findsNothing);
    },
  );
}

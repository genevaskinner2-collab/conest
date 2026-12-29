import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/matrix_account_policy.dart';
import 'package:conest/src/matrix_carrier.dart';
import 'package:conest/src/matrix_native.dart';
import 'package:conest/src/matrix_service.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/matrix_account_panel.dart';
import 'package:conest/src/ui/matrix_verification_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_matrix_native.dart';

class _Native extends FakeMatrixNative implements MatrixAccountApi {
  _Native([this.accountPolicy]) : super(FakeMatrixHub());

  @override
  final MatrixAccountPolicy? accountPolicy;

  String? failure;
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
    if (failure == op) {
      ops.add(op);
      throw StateError('unpublished native details');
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
  Map<String, dynamic>? _stored;
  int restores = 0;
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
  bool conestActive = true;

  @override
  bool get matrixShowMembership => false;

  @override
  bool Function() matrixAccountGuard() {
    final binding = _binding;
    final stored = _stored;
    return () => identical(_binding, binding) && identical(_stored, stored);
  }

  void replaceStored(Map<String, dynamic>? next) {
    _stored = next;
    notifyListeners();
  }

  @override
  MatrixCarrierStatus? get matrixStatus {
    if (matrixClient == null) {
      return const MatrixCarrierStatus(
        signedIn: true,
        syncing: false,
        userId: '@test:example.test',
      );
    }
    if (_stored == null) return null;
    return MatrixCarrierStatus(
      signedIn: true,
      syncing: false,
      userId: _stored!['userId'] as String,
    );
  }

  @override
  Future<void> retryMatrixClientRestore() async {
    restores++;
    try {
      await matrixClient!.restore(_stored!);
    } on StateError {
      // Like the controller, leave any failure on the client.
    }
  }

  @override
  Future<void> signOutOfMatrix({bool force = false}) async {
    signOuts++;
    if (force) forced++;
    await matrixClient?.signOut(force: force);
    if (_stored != null) replaceStored(null);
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

  final retry = find.byKey(const ValueKey('matrix-retry-restore'));
  final unavailable = find.byKey(const ValueKey('matrix-saved-account'));
  const saved = <String, dynamic>{
    'userId': '@saved:matrix.test',
    'homeserver': 'https://matrix.test',
    'deviceId': 'one',
  };
  Future<_Controller> failedRestore(WidgetTester tester, _Native native) async {
    final client = _client(native);
    final owner = _Controller(client)
      ..conestActive = false
      ..replaceStored(saved);
    await expectLater(client.restore(saved), throwsStateError);
    expect(client.sessionIncarnation, isNull);
    await _show(tester, owner);
    return owner;
  }

  final policy = NativeMatrixClient.tryCreate()?.accountPolicy;
  testWidgets(
    'the Matrix picker retires forms and stale account actions',
    (tester) async {
      const row = <String, dynamic>{
        ...saved,
        'store': 's00000000000000000000000000000002',
        'accessToken': 'fixture',
      };
      const accounts = <String, dynamic>{
        'version': 1,
        'accounts': [row],
      };
      final native = _Native(policy);
      final client = MatrixClientService(
        api: native,
        store: () async => (path: 'vault.matrix', passphrase: 'fixture'),
        onSession: (_) async => fail('Unexpected main login'),
        readPrimary: () => null,
        readAccounts: () => accounts,
        writeAccounts: (_, _) async => fail('Unexpected credential change'),
        canSwitchAccounts: () => true,
      );
      addTearDown(client.dispose);
      final controller = _Controller(client)..conestActive = false;
      await _show(tester, controller);
      await tester.enterText(password, 'previous');
      final entry = find.byKey(ObjectKey(client.personalAccounts.single));
      final stale = tester.widget<ListTile>(entry).onTap!;
      await tester.ensureVisible(entry);
      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(client.userId, row['userId']);
      expect(password, findsNothing);
      final main = find.byKey(const ValueKey('matrix-main-account'));
      native.hold('suspend_account').complete(row);
      await tester.ensureVisible(main);
      await tester.tap(main);
      await tester.pumpAndSettle();
      expect(client.personalMatrixAccount, isFalse);
      expect(empty(tester, password), isTrue);
      stale();
      await tester.pumpAndSettle();
      expect(native.ops, ['restore', 'start_sync', 'rooms', 'suspend_account']);
      await tester.enterText(user, 'old');
      final add = find.byKey(const ValueKey('matrix-add-account'));
      await tester.ensureVisible(add);
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(client.personalLoginPending, isTrue);
      expect(empty(tester, user), isTrue);
      expect(
        find.text('Sign in to an additional Matrix account'),
        findsOneWidget,
      );
    },
    skip: policy == null,
  );

  for (final step in ['restore', 'start_sync']) {
    testWidgets('Matrix saved account retries $step without a new login', (
      tester,
    ) async {
      final native = _Native()..failure = step;
      final owner = await failedRestore(tester, native);
      expect(unavailable, findsOneWidget);
      expect(find.textContaining('@saved:matrix.test'), findsOneWidget);
      expect(find.text('Unavailable'), findsOneWidget);
      expect(find.textContaining('unpublished native details'), findsNothing);
      expect(password, findsOneWidget);
      expect(find.text('Set up recovery'), findsNothing);
      expect(signOut, findsOneWidget);
      final stale = tester.widget<ButtonStyleButton>(retry).onPressed!;
      final held = native.hold('restore');
      await tester.tap(retry);
      stale();
      await tester.pump();
      expect(owner.restores, 1);
      expect(native.ops.where((op) => op == 'restore'), hasLength(2));
      expect(retry, findsNothing);
      expect(signOut, findsNothing);
      expect(tester.widget<TextField>(password).enabled, isFalse);
      held.completeError(StateError('unpublished native details'));
      await tester.pumpAndSettle();
      expect(find.textContaining('unpublished native details'), findsNothing);
      expect(retry, findsOneWidget);
      expect(owner._stored, same(saved));
      native.failure = null;
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(unavailable, findsNothing);
      expect(retry, findsNothing);
      expect(find.text('Set up recovery'), findsOneWidget);
      expect(native.ops, isNot(contains('login_password')));
      expect(native.ops, isNot(contains('logout')));
      expect(owner.restores, 2);
      expect(owner.matrixClient!.signedIn, isTrue);
      stale();
      expect(owner.restores, 2);
    });
  }

  testWidgets(
    'Matrix saved account allows keeping or removing an unavailable session',
    (tester) async {
      final native = _Native()..failure = 'restore';
      final owner = await failedRestore(tester, native);
      native.failure = 'logout';
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      expect(find.textContaining('unpublished native details'), findsNothing);
      await tester.tap(find.text('Keep signed in'));
      await tester.pumpAndSettle();
      expect(owner.forced, 0);
      expect(owner._stored, same(saved));
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      await tester.tap(force);
      await tester.pumpAndSettle();
      expect(owner.forced, 1);
      expect(owner._stored, isNull);
      expect(native.ops.where((op) => op == 'forget'), hasLength(1));
      expect(unavailable, findsNothing);
      expect(retry, findsNothing);
      expect(empty(tester, password), isTrue);
    },
  );

  testWidgets(
    'Matrix saved account rejects stale controls for a replacement with the same user',
    (tester) async {
      final native = _Native()..failure = 'restore';
      final owner = await failedRestore(tester, native);
      final oldRetry = tester.widget<ButtonStyleButton>(retry).onPressed!;
      final oldSignOut = tester.widget<TextButton>(signOut).onPressed!;
      await tester.enterText(password, 'fixture');
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      final confirm = tester.widget<FilledButton>(force).onPressed!;
      final replacement = {...saved, 'deviceId': 'two'};
      owner.replaceStored(replacement);
      confirm();
      await tester.pumpAndSettle();
      oldRetry();
      oldSignOut();
      await tester.pumpAndSettle();
      expect(owner.restores, 0);
      expect(owner.signOuts, 1);
      expect(owner.forced, 0);
      expect(owner._stored, same(replacement));
      expect(empty(tester, password), isTrue);
      expect(force, findsNothing);
      expect(retry, findsOneWidget);
    },
  );

  testWidgets(
    'Matrix saved account retires actions while a restore is pending',
    (tester) async {
      final native = _Native()..failure = 'restore';
      final owner = await failedRestore(tester, native);
      final oldRetry = tester.widget<ButtonStyleButton>(retry).onPressed!;
      final oldSignOut = tester.widget<TextButton>(signOut).onPressed!;
      final held = native.hold('restore');
      final pending = owner.matrixClient!.restore(saved);
      await tester.pump();
      oldRetry();
      oldSignOut();
      await tester.pump();
      expect(owner.restores, 0);
      expect(owner.signOuts, 0);
      expect(unavailable, findsNothing);
      held.complete(saved);
      await pending;
      await tester.pumpAndSettle();
      expect(owner.matrixClient!.signedIn, isTrue);
      expect(retry, findsNothing);
      expect(find.text('Set up recovery'), findsOneWidget);
    },
  );

  testWidgets(
    'Matrix saved account drops a late form failure on same-client replacement',
    (tester) async {
      final native = _Native()..failure = 'restore';
      final owner = await failedRestore(tester, native);
      owner.passwordRequest = Completer<void>();
      await tester.enterText(password, 'fixture');
      final submit = find.text('Sign in to Matrix');
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pump();
      expect(tester.widget<TextField>(password).enabled, isFalse);
      owner.replaceStored({...saved, 'deviceId': 'two'});
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(password).enabled, isTrue);
      await tester.enterText(password, 'new fixture');
      owner.passwordRequest!.completeError(
        StateError('unpublished native details'),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('unpublished native details'), findsNothing);
      expect(
        find.text(
          AppLocalizations.of(tester.element(password)).settingsActionFailed,
        ),
        findsNothing,
      );
      expect(empty(tester, password), isFalse);
    },
  );

  testWidgets(
    'Matrix saved account keeps sync and logout errors private on a live session',
    (tester) async {
      final native = _Native()..failure = 'logout';
      final client = _client(native);
      await _login(client);
      final owner = _Controller(client);
      await _show(tester, owner);
      native.emit({
        'type': 'sync_error',
        'error': 'SocketException unpublished native details',
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('Server not reached'), findsOneWidget);
      expect(find.textContaining('unpublished native details'), findsNothing);
      await tester.tap(signOut);
      await tester.pumpAndSettle();
      expect(find.textContaining('unpublished native details'), findsNothing);
      final old = tester.widget<FilledButton>(force).onPressed!;
      unawaited(
        showDialog<void>(
          context: tester.element(force),
          builder: (_) => const AlertDialog(content: Text('Cover')),
        ),
      );
      await tester.pumpAndSettle();
      old();
      await tester.pumpAndSettle();
      expect(find.text('Cover'), findsOneWidget);
      expect(owner.forced, 0);
      Navigator.of(tester.element(find.text('Cover'))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep signed in'));
      await tester.pumpAndSettle();
      expect(client.signedIn, isTrue);
    },
  );

  testWidgets(
    'Matrix saved account keeps browser callbacks local to the visible form',
    (tester) async {
      final owner = _Controller(_client());
      await _show(tester, owner);
      await tester.tap(find.text('Sign in with browser'));
      await tester.pump();
      unawaited(
        showDialog<void>(
          context: tester.element(password),
          builder: (_) => const AlertDialog(content: Text('Cover')),
        ),
      );
      await tester.pumpAndSettle();
      await owner.open(Uri.parse('https://signin.example.test/'));
      await tester.pumpAndSettle();
      expect(owner.launches, 0);
      Navigator.of(tester.element(find.text('Cover'))).pop();
      await tester.pumpAndSettle();
      expect(find.text('Copy link'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(owner.cancelled, 1);
      owner.browserRequest.complete();
      await tester.pumpAndSettle();
      expect(find.text('Copy link'), findsNothing);
    },
  );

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

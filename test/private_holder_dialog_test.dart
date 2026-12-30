import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/ui/private_holder_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _View {
  _View({this.online = true});
  final bool online;
  final updates = ChangeNotifier();
  bool current = true;
  bool active = true;
  int commits = 0;
  int stops = 0;
  bool fail = false;
  Completer<bool>? gate;
  PrivateHolderMode? selected;
  PrivateMatrixLoginHint? matrixLogin;
  final forms = <String>[];

  PrivateHolderEditor get editor => PrivateHolderEditor(
    deviceName: 'Kitchen tablet',
    sharing: true,
    changes: updates,
    current: () => current,
    matrixLogin: matrixLogin,
    accounts: [
      (
        kind: TransportKind.xmpp,
        name: 'work@example.test',
        mode: PrivateHolderMode.merge,
        available: online,
      ),
    ],
    prepare: (kind, mode) {
      expect(kind, TransportKind.xmpp);
      selected = mode;
      return () async {
        commits++;
        if (fail) throw StateError('sensitive detail');
        return gate == null ? true : await gate!.future;
      };
    },
    withdraw: () async {
      stops++;
      return true;
    },
  );

  Future<void> open(WidgetTester tester, {String language = 'en'}) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(updates.dispose);
    final edit = editor;
    await tester.pumpWidget(
      MaterialApp(
        locale: Locale(language),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => PrivateHolderDialog(
                  editor: edit,
                  active: () => active,
                  matrixLogin: (userId) {
                    forms.add(userId);
                    return const Text('Provider form');
                  },
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }
}

Finder _key(String id) => find.byKey(ValueKey('holder-$id'));

Future<void> _tap(WidgetTester tester, String id) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  const matrixId = '@alice:example.test';
  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets(
      'M45 linked Matrix ID requires review in ${locale.languageCode}',
      (tester) async {
        tester.view.physicalSize = const Size(340, 620);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final decisions = <bool>[];
        final view = _View()
          ..matrixLogin = (
            userId: matrixId,
            confirm: ({required bool consent}) {
              decisions.add(consent);
              return consent ? matrixId : null;
            },
          );
        await view.open(tester, language: locale.languageCode);
        expect(find.text(matrixId), findsNothing);
        await _tap(tester, 'matrix-review');
        final labels = AppLocalizations.of(
          tester.element(find.byType(PrivateHolderDialog)),
        );
        expect(find.text(labels.devicesMatrixIdHint), findsOneWidget);
        expect(find.text('Kitchen tablet'), findsOneWidget);
        expect(
          tester.widget<Text>(find.text(matrixId)).textDirection,
          TextDirection.ltr,
        );
        expect(view.forms, isEmpty);
        expect(decisions, isEmpty);
        final confirm = tester
            .widget<FilledButton>(_key('matrix-continue'))
            .onPressed!;
        await _tap(tester, 'matrix-continue');
        confirm();
        expect(decisions, [true]);
        expect(view.forms, [matrixId]);
        expect(find.text('Provider form'), findsOneWidget);
        expect(view.commits, 0);
        expect(view.stops, 0);
        view.current = false;
        view.updates.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.text('Provider form'), findsNothing);
        expect(find.byType(PrivateHolderDialog), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final change in ['cancel', 'expired', 'changed', 'retired']) {
    testWidgets('M45 linked Matrix $change review cannot open a form', (
      tester,
    ) async {
      final decisions = <bool>[];
      final view = _View()
        ..matrixLogin = (
          userId: matrixId,
          confirm: ({required bool consent}) {
            decisions.add(consent);
            return change == 'changed' ? '@different:example.test' : null;
          },
        );
      await view.open(tester);
      await _tap(tester, 'matrix-review');
      final confirm = tester
          .widget<FilledButton>(_key('matrix-continue'))
          .onPressed!;
      if (change == 'cancel') {
        await tester.tap(find.text('Cancel'));
      } else {
        if (change == 'retired') {
          view.active = false;
          view.updates.notifyListeners();
        }
        confirm();
      }
      await tester.pumpAndSettle();
      confirm();
      expect(decisions, change == 'retired' ? <bool>[] : [change != 'cancel']);
      expect(view.forms, isEmpty);
      expect(find.text(matrixId), findsNothing);
      expect(_key('matrix-continue'), findsNothing);
      expect(view.commits, 0);
      expect(view.stops, 0);
    });
  }

  testWidgets('a linked account needs a separate review before forwarding', (
    tester,
  ) async {
    final view = _View();
    await view.open(tester);
    expect(_key('matrix-review'), findsNothing);
    await _tap(tester, 'account-xmpp');
    expect(_key('xmpp-replace'), findsNothing);
    await _tap(tester, 'xmpp-relay');
    expect(view.selected, PrivateHolderMode.relay);
    expect(view.commits, 0);
    expect(find.text('Kitchen tablet'), findsOneWidget);
    expect(find.text('work@example.test'), findsOneWidget);
    expect(find.text('Available'), findsOneWidget);
    expect(find.textContaining('mobile data'), findsOneWidget);
    expect(find.textContaining('encrypted direct messages'), findsOneWidget);
    await _tap(tester, 'confirm');
    expect(view.commits, 1);
    expect(find.byType(PrivateHolderDialog), findsNothing);
  });

  testWidgets('an offline device offers only withdrawal', (tester) async {
    final view = _View(online: false);
    await view.open(tester);
    await _tap(tester, 'account-xmpp');
    expect(tester.widget<ListTile>(_key('xmpp-merge')).enabled, isFalse);
    expect(tester.widget<ListTile>(_key('xmpp-relay')).enabled, isFalse);
    expect(tester.widget<ListTile>(_key('xmpp-off')).enabled, isTrue);
    await _tap(tester, 'withdraw');
    expect(view.stops, 0);
    expect(find.textContaining('queued forwards'), findsOneWidget);
    await _tap(tester, 'confirm');
    expect(view.stops, 1);
    expect(view.commits, 0);
  });

  for (final change in ['profile', 'account', 'cancel']) {
    testWidgets('a $change change retires an open review', (tester) async {
      final view = _View();
      await view.open(tester);
      await _tap(tester, 'account-xmpp');
      await _tap(tester, 'xmpp-merge');
      final old = tester.widget<FilledButton>(_key('confirm')).onPressed!;
      if (change == 'cancel') {
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      } else {
        if (change == 'profile') {
          view.active = false;
        } else {
          view.current = false;
        }
        old();
        view.updates.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.text('work@example.test'), findsNothing);
        expect(find.textContaining('Open Devices again'), findsOneWidget);
      }
      old();
      expect(view.commits, 0);
    });
  }

  testWidgets('storage errors are visible without raw details', (tester) async {
    final view = _View()..fail = true;
    await view.open(tester);
    await _tap(tester, 'account-xmpp');
    await _tap(tester, 'xmpp-relay');
    await _tap(tester, 'confirm');
    expect(view.commits, 1);
    expect(find.textContaining('Could not save'), findsOneWidget);
    expect(find.textContaining('sensitive detail'), findsNothing);
    expect(_key('confirm'), findsNothing);
  });

  testWidgets('two confirmations cannot commit the same review twice', (
    tester,
  ) async {
    final view = _View()..gate = Completer<bool>();
    await view.open(tester);
    await _tap(tester, 'account-xmpp');
    await _tap(tester, 'xmpp-relay');
    final confirm = tester.widget<FilledButton>(_key('confirm')).onPressed!;
    confirm();
    confirm();
    await tester.pump();
    expect(view.commits, 1);
    view.gate!.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(PrivateHolderDialog), findsNothing);
  });

  testWidgets('the review fits a narrow right-to-left screen', (tester) async {
    tester.view.physicalSize = const Size(340, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final view = _View();
    await view.open(tester, language: 'ar');
    await _tap(tester, 'account-xmpp');
    await _tap(tester, 'xmpp-relay');
    expect(find.text('work@example.test'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _tap(tester, 'confirm');
    expect(view.commits, 1);
  });
}

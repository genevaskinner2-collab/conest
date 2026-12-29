import 'dart:async';

import 'package:conest/l10n/app_localizations.dart';
import 'package:conest/src/discord/discord_account.dart';
import 'package:conest/src/discord/discord_directory.dart';
import 'package:conest/src/discord/discord_service.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/ui/discord_client_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_discord.dart';

class _Controller extends Fake implements MessengerController {
  _Controller({bool dormant = false, bool oauth = false}) {
    if (dormant) {
      account = {'enabled': false};
    } else {
      first = hub.addUser('First preview').id;
      second = hub.addUser('Second preview').id;
    }
    discord = DiscordService(
      network: hub.network,
      canConnect: oauth ? () => true : null,
      readSessions: oauth ? () => sessions : null,
      writeSessions: oauth
          ? (next, current) async {
              if (current()) sessions = next;
            }
          : null,
      readAccount: () => account,
      writeAccount: _write,
    )..addListener(_changed);
    addTearDown(discord.dispose);
  }

  final hub = FakeDiscord();
  late final String first;
  late final String second;
  Map<String, Object?>? sessions;
  Map<String, Object?>? account;
  int removals = 0;
  bool failRemoval = false;
  Completer<void>? nextRemoval;

  @override
  Object appModeOwner = Object();
  @override
  late final DiscordService discord;
  final _listeners = <VoidCallback>{};
  @override
  void addListener(VoidCallback listener) => _listeners.add(listener);
  @override
  void removeListener(VoidCallback listener) => _listeners.remove(listener);

  void _changed() {
    for (final notify in _listeners.toList()) {
      notify();
    }
  }

  void replaceProfile({bool dormant = false}) {
    appModeOwner = Object();
    discord.retireProfile();
    sessions = null;
    account = dormant ? {'enabled': false} : null;
    _changed();
  }

  Future<void> _write(Map<String, Object?>? value) async {
    final owner = appModeOwner;
    if (value == null) {
      removals++;
      final pending = nextRemoval;
      nextRemoval = null;
      if (pending != null) await pending.future;
      if (failRemoval) throw StateError('unpublished storage details');
    }
    if (!identical(owner, appModeOwner)) return;
    account = value;
    _changed();
  }

  @override
  Future<void> Function()? get removeDormantDiscordAccount {
    final owner = appModeOwner;
    final saved = account;
    if (saved == null || discord.supported) return null;
    return () async {
      if (identical(owner, appModeOwner) && identical(saved, account)) {
        await _write(null);
      }
    };
  }
}

Future<void> _show(WidgetTester tester, _Controller owner) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: DiscordClientPanel(controller: owner),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _cover(WidgetTester tester, Finder finder) async {
  unawaited(
    showDialog<void>(
      context: tester.element(finder),
      builder: (_) => const AlertDialog(content: Text('Independent route')),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final remove = find.byKey(const ValueKey('discord-remove'));
  final connect = find.byKey(const ValueKey('discord-enable'));
  final dropdown = find.byKey(const ValueKey('discord-preview-profile'));
  final accept = find.byKey(const ValueKey('discord-accept-risk'));
  final signedIn = find.byKey(const ValueKey('discord-signed-in'));
  VoidCallback? removal(WidgetTester tester) =>
      tester.widget<OutlinedButton>(remove).onPressed;
  Finder saveFailure(WidgetTester tester) {
    final l10n = AppLocalizations.of(tester.element(remove));
    return find.text(l10n.uiSaveFailedValue534182(l10n.uiRetry9F5CD8));
  }

  testWidgets(
    'saved Discord server search stays offline and disappears on profile switch',
    (tester) async {
      final owner = _Controller(dormant: true, oauth: true);
      owner.sessions = {
        'version': 1,
        'accounts': [
          {
            'id': '123',
            'application': '100000000000000001',
            'username': 'person',
            'connections': false,
            'refresh': 'synthetic-grant',
            'offline': {
              'owner': '123',
              'savedAt': 1234567890000,
              'servers': [
                {'id': '456', 'name': 'Apple'},
                {'id': '999', 'name': 'Palm'},
              ],
            },
          },
        ],
      };
      await _show(tester, owner);
      final open = find.byKey(const ValueKey('discord-saved-servers-123'));
      if (!DiscordDirectory.features.offline) {
        expect(open, findsNothing);
        expect(find.text('Resume @person'), findsOneWidget);
        return;
      }
      await _tap(tester, open);
      expect(find.text('Palm'), findsOneWidget);
      expect(find.text('Apple'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('discord-offline-search')),
        'pAl',
      );
      await tester.pumpAndSettle();
      expect(find.text('Palm'), findsOneWidget);
      expect(find.text('Apple'), findsNothing);
      owner.replaceProfile();
      await tester.pumpAndSettle();
      expect(find.text('Palm'), findsNothing);
      expect(owner.hub.calls, isEmpty);
    },
    skip: !DiscordDirectory.available || !DiscordDirectory.features.sessions,
  );

  testWidgets(
    'resuming a saved login requires consent and forgetting leaves dormant data in place',
    (tester) async {
      final owner = _Controller(dormant: true, oauth: true);
      final original = owner.account;
      owner.sessions = {
        'version': 1,
        'accounts': [
          {
            'id': '123',
            'application': '100000000000000001',
            'username': 'person',
            'connections': true,
            'refresh': 'synthetic-grant',
          },
        ],
      };
      await _show(tester, owner);
      expect(owner.discord.standaloneSupported, isTrue);
      final saved = find.byKey(const ValueKey('discord-oauth-saved-123'));
      final forget = find.byKey(const ValueKey('discord-oauth-forget-123'));
      final remember = find.byKey(const ValueKey('discord-oauth-remember'));
      expect(find.text('Resume @person'), findsOneWidget);
      expect(find.textContaining('synthetic-grant'), findsNothing);
      expect(tester.widget<CheckboxListTile>(remember).value, isFalse);
      await _tap(tester, saved);
      expect(accept, findsOneWidget);
      expect(find.text('Discord account 123'), findsOneWidget);
      expect(find.text('Application 100000000000000001'), findsOneWidget);
      expect(find.textContaining('even those hidden'), findsOneWidget);
      expect(find.textContaining('Keep a refresh grant'), findsOneWidget);
      expect(find.textContaining('synthetic-grant'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(owner.discord.oauth.busy, isFalse);
      expect(saved, findsOneWidget);
      await _tap(tester, forget);
      expect(saved, findsNothing);
      expect(owner.account, same(original));
      expect(owner.sessions, isNull);
      expect(owner.discord.standaloneSupported, isFalse);
      expect(owner.hub.calls, isEmpty);
    },
    skip: !DiscordDirectory.available,
  );

  testWidgets(
    'OAuth onboarding uses only the visible public ID and current profile',
    (tester) async {
      final owner = _Controller(dormant: true, oauth: true);
      expect(owner.discord.standaloneSupported, isFalse);
      owner.replaceProfile();
      expect(owner.discord.standaloneSupported, isTrue);
      await _show(tester, owner);
      final input = find.byKey(const ValueKey('discord-oauth-application'));
      final login = find.byKey(const ValueKey('discord-oauth-connect'));
      final links = find.byKey(const ValueKey('discord-oauth-consent-links'));
      String value() => tester.widget<TextField>(input).controller!.text;
      VoidCallback? submit() => tester.widget<FilledButton>(login).onPressed;
      bool checked() => tester.widget<CheckboxListTile>(links).value!;
      const id = '123456789012345678';
      expect(value(), isEmpty);
      expect(submit(), isNull);
      await tester.enterText(input, 'data-$id');
      await tester.pumpAndSettle();
      expect(value(), isEmpty);
      expect(submit(), isNull);
      await tester.enterText(input, id);
      await tester.pumpAndSettle();
      expect(value(), id);
      expect(submit(), isNotNull);
      await tester.ensureVisible(links);
      await _tap(tester, links);
      expect(checked(), isTrue);
      await tester.ensureVisible(login);
      await _tap(tester, login);
      expect(accept, findsOneWidget);
      expect(find.text('Application $id'), findsOneWidget);
      expect(find.textContaining('even those hidden'), findsOneWidget);
      expect(find.textContaining('this session only'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(value(), id);
      expect(checked(), isFalse);
      final stale = submit()!;
      stale();
      await tester.pumpAndSettle();
      expect(accept, findsOneWidget);
      final previous = tester.widget<FilledButton>(accept).onPressed!;
      owner.replaceProfile();
      await tester.pumpAndSettle();
      previous();
      stale();
      await tester.pumpAndSettle();
      expect(accept, findsNothing);
      expect(value(), isEmpty);
      expect(submit(), isNull);
      expect(owner.discord.oauth.busy, isFalse);
      expect(owner.hub.calls, isEmpty);
    },
    skip: !DiscordDirectory.available || DiscordAccount.configured,
  );

  test(
    'Discord panel lifetime exposes only accepted offline previews',
    () async {
      final owner = _Controller();
      await owner.discord.enable(owner.first, acceptedRisk: true);
      final saved = owner.account!;
      expect(owner.discord.savedPreviewId, owner.first);
      final dormant = _Controller(dormant: true)..account = saved;
      expect(dormant.discord.savedPreviewId, isNull);
      expect(dormant.hub.calls, isEmpty);
      for (final invalid in [
        {...saved, 'enabled': false},
        {...saved, 'accepted': false},
        {...saved, 'previewProfile': owner.hub.newId()},
        {...saved, 'token': null},
      ]) {
        owner.account = invalid;
        expect(owner.discord.savedPreviewId, isNull);
      }
    },
  );

  testWidgets(
    'Discord panel lifetime rejects a mismatched client and stored preview',
    (tester) async {
      final owner = _Controller();
      await owner.discord.enable(owner.first, acceptedRisk: true);
      await _show(tester, owner);
      final stale = removal(tester)!;
      owner.account = {...owner.account!, 'previewProfile': owner.second};
      owner._changed();
      await tester.pumpAndSettle();
      expect(signedIn, findsNothing);
      expect(remove, findsNothing);
      stale();
      await tester.pumpAndSettle();
      expect(owner.removals, 0);
      expect(owner.discord.savedPreviewId, owner.second);
      await owner.discord.stop();
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(tester.element(remove));
      final savedLabel = find.text(
        '${l10n.discordLocalAccount} · Second preview',
      );
      expect(savedLabel, findsOneWidget);
      await _tap(tester, dropdown);
      await _tap(tester, find.text('First preview').last);
      expect(
        tester.widget<DropdownButton<String>>(dropdown).value,
        owner.first,
      );
      expect(savedLabel, findsOneWidget);
      expect(owner.discord.savedPreviewId, owner.second);
    },
  );

  for (final change in ['relogin', 'new selection']) {
    testWidgets(
      'Discord panel lifetime ignores retained removal after $change',
      (tester) async {
        final owner = _Controller();
        await owner.discord.enable(owner.first, acceptedRisk: true);
        await _show(tester, owner);
        final stale = removal(tester)!;
        if (change == 'relogin') {
          await owner.discord.stop();
          await owner.discord.start();
        } else {
          await owner.discord.enable(owner.second, acceptedRisk: true);
        }
        await tester.pumpAndSettle();
        final current = owner.discord.client!;
        final saved = owner.account;
        stale();
        await tester.pumpAndSettle();
        expect(owner.removals, 0);
        expect(owner.account, same(saved));
        expect(owner.discord.client, same(current));
        expect(signedIn, findsOneWidget);
        await _tap(tester, remove);
        expect(owner.removals, 1);
        expect(owner.account, isNull);
        expect(owner.discord.client, isNull);
      },
    );
  }

  testWidgets('Discord panel lifetime ignores covered dormant removal', (
    tester,
  ) async {
    final owner = _Controller(dormant: true);
    await _show(tester, owner);
    final stale = removal(tester)!;
    await _cover(tester, remove);
    stale();
    await tester.pumpAndSettle();
    expect(owner.removals, 0);
    expect(owner.account, isNotNull);
    expect(connect, findsNothing);
    expect(owner.hub.calls, isEmpty);
    Navigator.of(tester.element(find.text('Independent route'))).pop();
    await tester.pumpAndSettle();
    await _tap(tester, remove);
    expect(owner.removals, 1);
    expect(remove, findsNothing);
    expect(owner.hub.calls, isEmpty);
  });

  testWidgets(
    'Discord panel lifetime detaches a stalled dormant removal across vaults',
    (tester) async {
      final owner = _Controller(dormant: true);
      await _show(tester, owner);
      final first = owner.nextRemoval = Completer<void>();
      await _tap(tester, remove);
      expect(owner.removals, 1);
      expect(removal(tester), isNull);
      owner.replaceProfile(dormant: true);
      await tester.pumpAndSettle();
      expect(removal(tester), isNotNull);
      final second = owner.nextRemoval = Completer<void>();
      await _tap(tester, remove);
      expect(owner.removals, 2);
      first.completeError(StateError('prior vault'));
      await tester.pumpAndSettle();
      expect(removal(tester), isNull);
      expect(saveFailure(tester), findsNothing);
      second.complete();
      await tester.pumpAndSettle();
      expect(remove, findsNothing);
      expect(owner.hub.calls, isEmpty);
    },
  );

  testWidgets(
    'Discord panel lifetime retries failed removal without reopening a preview',
    (tester) async {
      final owner = _Controller();
      await owner.discord.enable(owner.first, acceptedRisk: true);
      await _show(tester, owner);
      final initialCalls = owner.hub.calls.length;
      final old = removal(tester)!;
      owner.failRemoval = true;
      await _tap(tester, remove);
      expect(tester.takeException(), isNull);
      expect(owner.discord.client, isNull);
      expect(owner.discord.enabled, isTrue);
      expect(signedIn, findsNothing);
      expect(remove, findsOneWidget);
      expect(saveFailure(tester), findsOneWidget);
      expect(find.textContaining('unpublished storage details'), findsNothing);
      owner.failRemoval = false;
      old();
      await tester.pumpAndSettle();
      expect(owner.removals, 1);
      await _tap(tester, remove);
      expect(owner.removals, 2);
      expect(owner.account, isNull);
      expect(remove, findsNothing);
      expect(owner.hub.calls.length, initialCalls);
    },
  );

  testWidgets(
    'Discord panel lifetime retires retry when saved selection changes before rebuild',
    (tester) async {
      final owner = _Controller();
      await owner.discord.enable(owner.first, acceptedRisk: true);
      await owner.discord.stop();
      await _show(tester, owner);
      expect(signedIn, findsNothing);
      expect(remove, findsOneWidget);
      final stale = removal(tester)!;
      final replacement = {...owner.account!, 'previewProfile': owner.second};
      owner.account = replacement;
      stale();
      await tester.pumpAndSettle();
      expect(owner.removals, 0);
      expect(owner.account, same(replacement));
    },
  );

  testWidgets(
    'Discord panel lifetime stale warning cannot dismiss a newer route',
    (tester) async {
      final owner = _Controller();
      await _show(tester, owner);
      await _tap(tester, connect);
      final old = tester.widget<FilledButton>(accept).onPressed!;
      await _cover(tester, accept);
      owner.replaceProfile();
      await tester.pumpAndSettle();
      old();
      await tester.pumpAndSettle();
      expect(find.text('Independent route'), findsOneWidget);
      Navigator.of(tester.element(find.text('Independent route'))).pop();
      await tester.pumpAndSettle();
      expect(accept, findsNothing);
      expect(owner.hub.calls, isEmpty);
      expect(tester.widget<FilledButton>(connect).onPressed, isNotNull);
    },
  );

  testWidgets(
    'Discord panel lifetime rejects selection and consent controls from a previous vault',
    (tester) async {
      final owner = _Controller();
      await _show(tester, owner);
      final oldChoice = tester
          .widget<DropdownButton<String>>(dropdown)
          .onChanged!;
      final oldContinue = tester.widget<FilledButton>(connect).onPressed!;
      owner.replaceProfile();
      await tester.pumpAndSettle();
      oldChoice(owner.second);
      oldContinue();
      await tester.pumpAndSettle();
      expect(accept, findsNothing);
      expect(
        tester.widget<DropdownButton<String>>(dropdown).value,
        owner.first,
      );
      expect(owner.hub.calls, isEmpty);
      await _tap(tester, connect);
      await _tap(tester, find.text('Cancel'));
      expect(owner.hub.calls, isEmpty);
      await _tap(tester, connect);
      await _tap(tester, accept);
      expect(owner.discord.client!.selfId, owner.first);
      expect(signedIn, findsOneWidget);
    },
  );
}

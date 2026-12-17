import 'dart:async';

import 'package:conest/src/discord/discord_bot_install.dart';
import 'package:conest/src/ui/discord_bot_install_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _app = '100000000000000001';
const _channel = '100000000000000002';
const _other = '100000000000000003';

DiscordBotEvidence _proof({
  String app = _app,
  String channel = _channel,
  bool bot = true,
  int mask = 68608,
}) => (applicationId: app, channelId: channel, isBot: bot, permissions: mask);

class _Port implements DiscordBotInstallPort {
  Uri? opened;
  int checks = 0;
  final evidence = Completer<DiscordBotEvidence?>();

  @override
  Future<void> openInvite(Uri invite) async {
    expect(opened, isNull);
    opened = invite;
  }

  @override
  Future<DiscordBotEvidence?> checkChannel(String channelId) {
    expect(opened, isNotNull);
    expect(channelId, _channel);
    expect(++checks, 1);
    return evidence.future;
  }
}

DiscordBotInstall _attempt(_Port port) => DiscordBotInstall(
  applicationId: _app,
  channelId: _channel,
  port: port,
);

void main() {
  test('only an explicit action opens a bot-only invite', () async {
    final port = _Port();
    final install = _attempt(port);
    expect(await install.confirm(), isFalse);
    expect(port.opened, isNull);
    await install.open();
    expect(port.opened!.origin, 'https://discord.com');
    expect(port.opened!.path, '/oauth2/authorize');
    expect(port.opened!.queryParameters, {
      'client_id': _app,
      'scope': 'bot',
      'permissions': '68608',
    });
    expect(port.checks, 0);
    expect(install.state, DiscordInstallState.awaitingConfirmation);
  });

  test('invalid IDs never reach the port', () {
    final port = _Port();
    for (final id in ['', 'not-an-id', '18446744073709551616', '$_app&x=1']) {
      expect(
        () => DiscordBotInstall(
          applicationId: id,
          channelId: _channel,
          port: port,
        ),
        throwsFormatException,
      );
    }
    expect(port.opened, isNull);
  });

  for (final entry in <String, DiscordBotEvidence?>{
    'no evidence': null,
    'another application': _proof(app: _other),
    'another channel': _proof(channel: _other),
    'a user account': _proof(bot: false),
    'no view permission': _proof(mask: 68608 - 1024),
    'no send permission': _proof(mask: 68608 - 2048),
    'no history permission': _proof(mask: 68608 - 65536),
    'negative mask': _proof(mask: -1),
  }.entries) {
    test('rejects ${entry.key}', () async {
      final port = _Port();
      final install = _attempt(port);
      await install.open();
      port.evidence.complete(entry.value);
      expect(await install.confirm(), isFalse);
      expect(install.state, DiscordInstallState.rejected);
    });
  }

  test('cancellation wins over a late successful check', () async {
    final port = _Port();
    final install = _attempt(port);
    await install.open();
    final pending = install.confirm();
    expect(await install.confirm(), isFalse);
    install.cancel();
    port.evidence.complete(_proof());
    expect(await pending, isFalse);
    expect(install.state, DiscordInstallState.cancelled);
  });

  test('an unavailable port cannot confirm installation', () async {
    final port = _Port();
    final install = _attempt(port);
    await install.open();
    final pending = install.confirm();
    port.evidence.completeError(Exception('offline'));
    expect(await pending, isFalse);
    expect(install.state, DiscordInstallState.failed);
  });

  testWidgets('preview and confirmation are separate user actions', (
    tester,
  ) async {
    final port = _Port();
    final install = _attempt(port);
    var completed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DiscordBotInstallPanel(
            install: install,
            labels: (
              application: 'Bot',
              channel: 'Channel',
              viewChannel: 'View channel',
              sendMessages: 'Send messages',
              readHistory: 'Read message history',
              openInvite: 'Open invite',
              confirm: 'Verify access',
              cancel: 'Cancel',
              rejected: 'Access missing',
              failed: 'Check failed',
              complete: 'Verified',
            ),
            onConfirmed: () => completed++,
            onCancel: () => fail('Unexpected cancellation'),
          ),
        ),
      ),
    );
    for (final label in [
      'Bot $_app',
      'Channel $_channel',
      'View channel',
      'Send messages',
      'Read message history',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    expect(port.opened, isNull);
    await tester.tap(find.text('Open invite'));
    await tester.pumpAndSettle();
    expect(completed, 0);
    expect(port.checks, 0);
    await tester.tap(find.text('Verify access'));
    await tester.pump();
    expect(completed, 0);
    port.evidence.complete(_proof());
    await tester.pumpAndSettle();
    expect(completed, 1);
    expect(find.text('Verified'), findsOneWidget);
    expect(await install.confirm(), isFalse);
  });
}

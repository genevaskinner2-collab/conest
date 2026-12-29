import 'dart:convert';
import 'dart:io';

import 'package:conest/src/telegram/telegram_models.dart';
import 'package:conest/src/telegram/telegram_mods.dart';
import 'package:conest/src/telegram/telegram_rules.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_td_engine.dart';

TelegramMods _mods(List<Map<String, String>> rules) {
  final mods = TelegramMods();
  expect(
    mods.install(
      jsonEncode({
        'id': 'example',
        'name': 'Example',
        'permissions': ['readMessages', 'editOutgoing', 'commands'],
        'rules': rules,
      }),
    ),
    isTrue,
  );
  return mods;
}

void main() {
  test('M30 blocking rules precede ordered literal replacements', () {
    final mode = Platform.environment['CONEST_TELEGRAM_NATIVE'];
    if (mode != null) expect(TelegramRules.native, mode == '1');
    final mods = _mods([
      {'do': 'command', 'name': 'greet', 'insert': 'Привет'},
      {'do': 'replace', 'from': 'привет', 'to': 'safe'},
      {'do': 'block', 'contains': 'ПРИВЕТ'},
      {'do': 'replace', 'from': 'aba', 'to': 'Б'},
      {'do': 'replace', 'from': 'б', 'to': 'YES'},
      {'do': 'replace', 'from': '🪶', 'to': ''},
    ]);
    expect(mods.outgoing('/greet hello'), isNull);
    expect(mods.outgoing('/greet hello', botChat: true), '/greet hello');
    expect(mods.outgoing('ПРИвет'), isNull);
    expect(mods.outgoing('ABAbA 🪶!'), 'YESbA !');
    expect(mods.outgoing('ΣABAbA!'), 'ΣYESbA!');
    expect(mods.outgoing('🪶'), isNull);
    expect(mods.outgoing('Not changed!'), 'Not changed!');
  });

  test('M30 incoming filters respect changed settings and permissions', () {
    final message = TgMessage.parse(
      FakeTdEngine.message(id: 1, chatId: 1, text: 'a НОВОЕ here'),
    )!;
    final mods = _mods([
      {'do': 'hide', 'contains': 'новое'},
    ]);
    expect(mods.hidden(message), isTrue);
    final plugin = mods.plugins.single as TelegramRulePlugin;
    plugin.hideWords[0] = 'different';
    expect(mods.hidden(message), isFalse);
    plugin.hideWords[0] = 'новое';
    plugin.permissions.remove(TelegramPermission.readMessages);
    expect(mods.hidden(message), isFalse);
    mods.hiddenWords = ['НОВОЕ'];
    expect(mods.hidden(message), isTrue);
    mods.hiddenWords[0] = 'old';
    expect(mods.hidden(message), isFalse);
  });

  test('M30 excessive intermediate size and appended tail block the send', () {
    final expand = {'do': 'replace', 'from': 'a', 'to': 'B' * 200};
    final mods = _mods([expand]);
    expect(mods.outgoing('a' * 25), 'B' * 5000);
    expect(mods.outgoing('a' * 327 + 'g' * 136), 'B' * 65400 + 'g' * 136);
    expect(mods.outgoing('a' * 327 + 'g' * 137), isNull);
    final shrink = _mods([
      expand,
      {'do': 'replace', 'from': 'b' * 200, 'to': 'X'},
    ]);
    expect(shrink.outgoing('a' * 25), 'X' * 25);
    expect(shrink.outgoing('a' * 400), isNull);
  });
}

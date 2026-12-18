import 'dart:convert';

import 'package:conest/src/xmpp/xmpp_chats.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const jid = 'peer@example.org';
  final original = XmppChatMessage(
    id: 'm',
    stanzaId: 'stanza',
    from: jid,
    text: 'caption',
    at: DateTime.utc(2026),
    outgoing: false,
    state: XmppMessageState.delivered,
    security: XmppSecurity.omemo2Verified,
    replyTo: 'parent',
    replySnippet: 'quoted text',
    reactions: const {
      '👍': {'peer'},
    },
    fileUrl: 'https://example.org/attachment',
  );

  void expectRetracted(XmppChatMessage message) {
    expect(message.retracted, isTrue);
    expect(message.text, isEmpty);
    expect(message.fileUrl, isNull);
    expect(message.replySnippet, isNull);
    expect(message.reactions, isEmpty);
    final json = message.toJson();
    for (final key in ['file', 'replySnippet', 'reactions']) {
      expect(json.containsKey(key), isFalse);
    }
    expect(message.id, original.id);
    expect(message.stanzaId, original.stanzaId);
    expect(message.from, original.from);
    expect(message.at, original.at);
    expect(message.security, original.security);
  }

  test('the client retraction clears the file link and quoted content', () {
    final message = original.copyWith(retracted: true, text: '');
    expectRetracted(message);
    expect(original.fileUrl, isNotNull);
    expect(original.replySnippet, 'quoted text');
  });

  test('legacy retracted records discard stale content on restore', () {
    final legacy = {...original.toJson(), 'retracted': true};
    final restored = XmppChatMessage.fromJson(jsonDecode(jsonEncode(legacy)));
    expectRetracted(restored!);
  });

  test('late reactions cannot repopulate the retracted row', () {
    final removed = original.copyWith(retracted: true, text: '');
    final updated = removed.copyWith(
      reactions: const {
        '❤️': {'other'},
      },
      state: XmppMessageState.read,
    );
    expect(updated.reactions, isEmpty);
    expect(updated.state, XmppMessageState.read);
    expectRetracted(updated);
  });

  test('restart keeps unread and archive state and rejects replay', () {
    final chats = const XmppChats(archiveLast: 'cursor').addMessage(
      jid,
      original,
    );
    final removed = chats.updateMessage(
      jid,
      (m) => m.id == original.id,
      (m) => m.copyWith(retracted: true, text: ''),
    );
    final restored = XmppChats.fromJson(jsonDecode(jsonEncode(removed)));
    final replay = restored.addMessage(jid, original);
    expect(replay.archiveLast, 'cursor');
    final chat = replay.chats[jid]!;
    expect(chat.unread, 1);
    expect(chat.lastStanzaId, 'stanza');
    expectRetracted(chat.messages.single);
  });

  test('ordinary messages keep attachment, reply and reaction data', () {
    final live = original.copyWith(state: XmppMessageState.read);
    final restored = XmppChatMessage.fromJson(jsonDecode(jsonEncode(live)));
    expect(restored!.toJson(), live.toJson());
    expect(restored.fileUrl, original.fileUrl);
    expect(restored.replySnippet, original.replySnippet);
    expect(restored.reactions, original.reactions);
  });
}

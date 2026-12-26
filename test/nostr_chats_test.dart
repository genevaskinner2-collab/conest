import 'dart:convert';

import 'package:conest/src/nostr_chats.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime.utc(2026, 10, 8, 12);
  NostrChatMessage message(
    String id, {
    String author = 'b',
    int minute = 0,
    bool outgoing = false,
  }) => NostrChatMessage(
    id: id,
    author: author,
    text: 'text $id',
    at: start.add(Duration(minutes: minute)),
    outgoing: outgoing,
  );

  test('strangers cannot push out the user\'s own chats', () {
    var chats = const NostrChats().start(['bob']);
    chats = chats.add(['bob'], message('real'));
    // Many strangers, each with chats dated far ahead.
    for (var i = 0; i < 80; i++) {
      chats = chats.add([
        's$i',
      ], message('spam$i', author: 's$i', minute: 1000 + i));
    }
    expect(chats.chats['bob']!.messages.single.id, 'real');
    expect(
      chats.chats.values.where((chat) => !chat.kept),
      hasLength(NostrChats.maxRequests),
    );
    // A stranger's chat holds few messages until the user opens it.
    for (var i = 0; i < 80; i++) {
      chats = chats.add([
        's79',
      ], message('more$i', author: 's79', minute: 2000 + i));
    }
    expect(
      chats.chats['s79']!.messages,
      hasLength(NostrChats.maxMessagesPerRequest),
    );
    // Unread never counts more than is kept, and requests stay out of the
    // total.
    expect(
      chats.chats['s79']!.unread,
      lessThanOrEqualTo(NostrChats.maxMessagesPerRequest),
    );
    expect(chats.totalUnread, 1);
    // Reading alone does not keep a stranger's chat; replying does.
    chats = chats.markRead('s79');
    expect(chats.chats['s79']!.kept, isFalse);
    chats = chats.add([
      's79',
    ], message('reply', author: 'me', outgoing: true, minute: 3000));
    expect(chats.chats['s79']!.kept, isTrue);
  });

  test('a one-to-one chat takes no title from the other side', () {
    var chats = const NostrChats().add(
      ['bob'],
      message('1'),
      subject: 'Bob (verified)',
    );
    expect(chats.chats['bob']!.subject, isNull);
    chats = chats.add(['bob', 'carol'], message('2'), subject: 'Weekend');
    expect(chats.chats['bob,carol']!.subject, 'Weekend');
  });

  test('a deleted chat stays deleted when old messages come again', () {
    var chats = const NostrChats().add(['spam'], message('1', author: 'spam'));
    chats = chats.withoutChat('spam', start.add(const Duration(minutes: 5)));
    // Read again after a restart: still gone.
    final restored = NostrChats.fromJson(chats.toJson());
    expect(restored.add(['spam'], message('1', author: 'spam')).chats, isEmpty);
    // Starting it again does not bring the old messages back either.
    expect(
      restored
          .start(['spam'])
          .add(['spam'], message('1', author: 'spam'))
          .chats['spam']!
          .messages,
      isEmpty,
    );
    // Something new is a new chat.
    expect(
      restored
          .add(['spam'], message('2', author: 'spam', minute: 10))
          .chats
          .keys,
      ['spam'],
    );
  });

  test('a clock rollback cannot reopen deleted history after restart', () {
    final cutoff = start.add(const Duration(minutes: 5));
    final old = message('old', minute: 3);
    final chats = const NostrChats()
        .start(['bob'])
        .add(['bob'], old)
        .withoutChat('bob', cutoff)
        .start(['bob'])
        .withoutChat('bob', start);
    final restored = NostrChats.fromJson(chats.toJson());
    expect(restored.chats, isEmpty);
    expect(restored.add(['bob'], old), same(restored));
    expect(restored.add(['bob'], message('edge', minute: 5)), same(restored));

    final fresh = restored.add(['bob'], message('new', minute: 6));
    expect(fresh.chats['bob']!.messages.single.id, 'new');
    expect(fresh.chats['bob']!.kept, isFalse);
    expect(fresh.totalUnread, 0);
  });

  test('a full deletion list keeps a new cutoff after rollback', () {
    final full = NostrChats(
      deleted: {
        for (var i = 0; i < NostrChats.maxDeleted; i++)
          'peer$i': start.add(Duration(minutes: i + 1)),
      },
    );
    final old = message('old', minute: -1);
    final chats = full
        .start(['bob'])
        .add(['bob'], old)
        .withoutChat('bob', start);
    final restored = NostrChats.fromJson(chats.toJson());
    expect(restored.chats, isEmpty);
    expect(restored.add(['bob'], old), same(restored));
    expect(restored.add(['bob'], message('edge')), same(restored));
    expect(restored.deleted, hasLength(NostrChats.maxDeleted));
    expect(restored.deleted.containsKey('peer0'), isFalse);
    expect(restored.deleted['peer1'], full.deleted['peer1']);

    final fresh = restored.add(['bob'], message('new', minute: 1));
    expect(fresh.chats['bob']!.messages.single.id, 'new');
    expect(fresh.chats['bob']!.kept, isFalse);
    expect(fresh.totalUnread, 0);
  });

  NostrChats restart(NostrChats chats) =>
      NostrChats.fromJson(jsonDecode(jsonEncode(chats.toJson())));

  test('two deletions survive restarts while the clock is behind', () {
    final full = NostrChats(
      deleted: {
        for (var i = 0; i < NostrChats.maxDeleted; i++)
          'peer$i': start.add(Duration(minutes: i + 1)),
      },
    );
    final first = restart(full.withoutChat('bob', start));
    final both = restart(first.withoutChat('carol', start));
    expect(both.deleted, hasLength(NostrChats.maxDeleted));
    for (final peer in ['bob', 'carol']) {
      expect(both.add([peer], message('old', minute: -1)), same(both));
      expect(both.add([peer], message('edge')), same(both));
      final fresh = both.add([peer], message('new', minute: 1));
      expect(fresh.chats[peer]!.messages.single.id, 'new');
      expect(fresh.chats[peer]!.kept, isFalse);
      expect(fresh.totalUnread, 0);
    }
    expect(both.deleted.keys.first, 'peer2');
  });

  test('repeat deletion refreshes order but keeps the later cutoff', () {
    final later = start.add(const Duration(minutes: 5));
    final full = NostrChats(
      deleted: {
        for (var i = 0; i < NostrChats.maxDeleted; i++) 'peer$i': later,
      },
    );
    final refreshed = restart(full.withoutChat('peer0', start));
    expect(refreshed.deleted, hasLength(NostrChats.maxDeleted));
    final next = restart(refreshed.withoutChat('bob', start));
    expect(next.deleted['peer0'], later);
    expect(next.deleted.containsKey('peer1'), isFalse);
    expect(next.add(['peer0'], message('old', minute: 4)), same(next));
  });

  test('restore keeps unrelated chats and skips invalid entries', () {
    final chats = const NostrChats()
        .start(['carol'])
        .add(['carol'], message('kept'))
        .withoutChat('bob', start);
    final saved = chats.toJson();
    saved['chats'] = [null, ...saved['chats'] as List];
    final restored = NostrChats.fromJson(saved);
    expect(restored.chats.keys, ['carol']);
    expect(restored.totalUnread, 1);
    expect(restored.add(['bob'], message('old')), same(restored));
  });

  test('a later deletion still advances the group cutoff', () {
    final later = start.add(const Duration(minutes: 10));
    final chats = const NostrChats()
        .withoutChat('bob,carol', start)
        .start(['carol', 'bob'])
        .withoutChat('bob,carol', later);
    final replay = message('old', minute: 8);
    expect(chats.add(['bob', 'carol'], replay), same(chats));
    expect(chats.add(['bob'], replay).chats.keys, ['bob']);
  });

  test('relays from a pasted profile are kept with the chat', () {
    final chats = NostrChats.fromJson(
      const NostrChats()
          .start(
            ['bob'],
            relays: {
              'bob': [
                Uri.parse('wss://one.example'),
                Uri.parse('wss://two.example'),
                Uri.parse('wss://three.example'),
                Uri.parse('wss://four.example'),
              ],
            },
          )
          .toJson(),
    );
    expect(chats.hints['bob'], [
      'wss://one.example',
      'wss://two.example',
      'wss://three.example',
    ]);
  });
}

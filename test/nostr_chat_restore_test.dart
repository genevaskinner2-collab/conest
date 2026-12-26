import 'dart:convert';

import 'package:conest/src/nostr_chats.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final message = NostrChatMessage(
    id: 'direct',
    author: 'bob',
    text: 'hello',
    at: DateTime.utc(2026),
    outgoing: false,
  );
  final direct = const NostrChats().start(['bob']).add(['bob'], message);

  NostrChats restore(Map<String, dynamic> extra) {
    final saved = direct.toJson();
    saved['chats'] = [...saved['chats'] as List, extra];
    return NostrChats.fromJson(jsonDecode(jsonEncode(saved)));
  }

  for (final people in [
    ['bob'],
    ['bob', 'carol'],
  ]) {
    final key = people.join(',');
    test('a damaged duplicate cannot erase $key in either order', () {
      final original = const NostrChats().start(people).add(people, message);
      final valid = original.chats[key]!.toJson();
      for (final damage in [
        {'messages': false},
        {
          'messages': [
            {...message.toJson(), 'at': false},
          ],
        },
        {'unread': 'invalid'},
      ]) {
        final broken = {
          ...valid,
          'people': people.reversed.toList(),
          ...damage,
        };
        for (final rows in [
          [valid, broken],
          [broken, valid],
        ]) {
          final saved = jsonEncode({'chats': rows});
          final restored = NostrChats.fromJson(jsonDecode(saved));
          expect(restored.toJson(), original.toJson());
          expect(restored.totalUnread, 1);
        }
      }
    });
  }

  test('a valid empty duplicate still replaces earlier history', () {
    final empty = const NostrChat(people: ['bob']).toJson();
    final restored = restore(empty);
    expect(restored.chats['bob']!.messages, isEmpty);
    expect(restored.totalUnread, 0);
  });

  test('a damaged group cannot replace a direct chat on restart', () {
    for (final invalid in [null, 42, '', ' ', 'bob', 'carol,dave']) {
      final restored = restore({
        'people': ['bob', invalid],
        'messages': [
          {...message.toJson(), 'id': 'group'},
        ],
      });
      expect(restored.chats.keys, ['bob']);
      expect(restored.chats['bob']!.messages.single.id, 'direct');
      expect(restored.totalUnread, 1);
    }
  });

  test('a bad timestamp skips one row and preserves unread state', () {
    final restored = restore({
      'people': ['dave', 'carol'],
      'messages': [
        {...message.toJson(), 'at': 42},
        {...message.toJson(), 'id': 'valid', 'author': 'carol'},
      ],
      'unread': 2,
    });
    final request = restored.chats['carol,dave']!;
    expect(request.messages.single.id, 'valid');
    expect(request.unread, 1);
    expect(request.kept, isFalse);
    expect(restored.totalUnread, 1);
    expect(restored.markRead('bob').totalUnread, 0);
  });

  test('a broken chat list preserves replay cutoffs and names', () {
    final saved = direct.withoutChat('bob', message.at).named('bob', 'Bob');
    final json = saved.toJson()..['chats'] = false;
    final restored = NostrChats.fromJson(jsonDecode(jsonEncode(json)));
    expect(restored.chats, isEmpty);
    expect(restored.names['bob'], 'Bob');
    expect(restored.add(['bob'], message), same(restored));
  });

  test('oversized groups and negative badges cannot alter totals', () {
    final people = List.generate(NostrChats.maxPeople + 1, (i) => 'p$i');
    expect(restore({'people': people}).chats.keys, ['bob']);
    final restored = restore({
      'people': ['carol'],
      'unread': -1,
      'kept': true,
      'messages': [
        {...message.toJson(), 'author': 'carol'},
      ],
    });
    expect(restored.totalUnread, 1);
    expect(restored.chats['carol']!.unread, 0);
  });

  test('invalid optional fields do not interrupt other chats', () {
    final restored = restore({
      'people': ['carol'],
      'messages': false,
      'subject': 42,
      'unread': 'many',
    });
    expect(restored.chats['carol']!.messages, isEmpty);
    expect(restored.chats['carol']!.subject, isNull);
    expect(restored.chats['carol']!.unread, 0);
    expect(restored.totalUnread, 1);
  });
}

import 'dart:convert';

import 'package:conest/src/account/notification_routes.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late NotificationRoutes routes;
  late NotificationSession first;
  late NotificationSession second;

  setUp(() {
    routes = NotificationRoutes();
    first = routes.attach('one');
    second = routes.attach('two');
  });

  test('identical chats retain separate accounts and read boundaries', () {
    final a = first.issue('same', throughMessageId: 'm1', canMarkRead: true);
    final b = second.issue('same', throughMessageId: 'm2', canMarkRead: true);
    expect(routes.takeIfCurrent(b, 'markRead')?.target, (
      accountId: 'two',
      chat: 'same',
      throughMessageId: 'm2',
    ));
    expect(routes.takeIfCurrent(a, 'markRead')?.target, (
      accountId: 'one',
      chat: 'same',
      throughMessageId: 'm1',
    ));
    expect(routes.takeIfCurrent(a, 'open'), isNull);
  });

  test('a consumed read cannot cross a same-account login', () async {
    final id = first.issue('chat', throughMessageId: 'm1', canMarkRead: true);
    final read = routes.takeIfCurrent(id, 'markRead')!;
    final delayed = Future(() {
      expect(read.target, isNull);
      expect(read.dispatchIfCurrent(first, (_, _) => fail('stale')), isFalse);
    });
    first.close();
    final replacement = routes.attach('one');
    await delayed;
    expect(
      read.dispatchIfCurrent(replacement, (_, _) => fail('redirected')),
      isFalse,
    );
  });

  test('implicit replacement revokes a consumed reply', () {
    final id = first.issue('chat', canReply: true);
    final reply = routes.takeIfCurrent(id, 'reply')!;
    routes.attach('one');
    expect(reply.dispatchIfCurrent(first, (_, _) => fail('stale')), isFalse);
  });

  test('the original read boundary survives until one dispatch', () {
    final id = first.issue('chat', throughMessageId: 'm1', canMarkRead: true);
    expect(routes.takeIfCurrent(id, 'reply'), isNull);
    final read = routes.takeIfCurrent(id, 'markRead')!;
    first.issue('chat', throughMessageId: 'm2', canMarkRead: true);
    expect(read.dispatchIfCurrent(second, (_, _) => fail('wrong')), isFalse);
    final unrelated = NotificationRoutes().attach('one');
    expect(
      read.dispatchIfCurrent(unrelated, (_, _) => fail('wrong login')),
      isFalse,
    );
    final sent = read.dispatchIfCurrent(first, (target, action) {
      expect(target.accountId, 'one');
      expect(target.chat, 'chat');
      expect(target.throughMessageId, 'm1');
      expect(action, 'markRead');
      expect(read.dispatchIfCurrent(first, (_, _) => fail('twice')), isFalse);
    });
    expect(sent, isTrue);
    expect(read.target, isNull);
    expect(read.dispatchIfCurrent(first, (_, _) => fail('replay')), isFalse);
  });

  test('replacement invalidates only the old notification', () {
    final old = first.issue('chat', canReply: true);
    final other = first.issue('other');
    final latest = first.issue('chat');
    first.dismiss(old);
    second.dismiss(latest);
    expect(routes.takeIfCurrent(old, 'reply'), isNull);
    expect(routes.takeIfCurrent(latest, 'reply'), isNull);
    expect(routes.takeIfCurrent(latest, 'open')?.target?.chat, 'chat');
    first.dismiss(other);
    expect(routes.takeIfCurrent(other, 'open'), isNull);
  });

  test('unknown and unoffered actions do not consume a valid reply', () {
    final id = first.issue('chat', throughMessageId: 'm', canReply: true);
    expect(routes.takeIfCurrent(id, 'delete'), isNull);
    expect(routes.takeIfCurrent(id, 'markRead'), isNull);
    expect(routes.takeIfCurrent(id, 'reply')?.target?.accountId, 'one');
    expect(routes.takeIfCurrent(id, 'reply'), isNull);
  });

  test('relogin revokes old handles without affecting other logins', () {
    final stale = first.issue('chat');
    final other = second.issue('chat');
    final replacement = routes.attach('one');
    final fresh = replacement.issue('chat');
    first.close();
    first.dismiss(fresh);
    expect(() => first.issue('chat'), throwsStateError);
    expect(routes.takeIfCurrent(stale, 'open'), isNull);
    expect(routes.takeIfCurrent(fresh, 'open')?.target?.accountId, 'one');
    expect(routes.takeIfCurrent(other, 'open')?.target?.accountId, 'two');
  });

  test('restart and logout invalidate callbacks', () {
    final id = first.issue('chat');
    final restarted = NotificationRoutes()..attach('one');
    expect(restarted.takeIfCurrent(id, 'open'), isNull);
    first.close();
    expect(routes.takeIfCurrent(id, 'open'), isNull);
  });

  test('invalid input cannot replace a live notification', () {
    final id = first.issue('chat');
    expect(() => routes.attach(' '), throwsArgumentError);
    expect(() => first.issue(''), throwsArgumentError);
    expect(() => first.issue('chat', canMarkRead: true), throwsArgumentError);
    expect(routes.takeIfCurrent(id, 'open')?.target?.chat, 'chat');
  });

  test('account and chat IDs must survive UTF-8 encoding', () {
    for (final id in ['x\ud800', '\udfffy']) {
      expect(utf8.decode(utf8.encode(id)), isNot(id));
      expect(() => routes.attach(id), throwsArgumentError);
      expect(() => first.issue(id), throwsArgumentError);
    }
  });

  test('a malformed read boundary cannot replace a live route', () {
    final id = first.issue('chat', throughMessageId: 'm1', canMarkRead: true);
    expect(
      () => first.issue('chat', throughMessageId: 'm\ud800', canMarkRead: true),
      throwsArgumentError,
    );
    final read = routes.takeIfCurrent(id, 'markRead');
    expect(read?.target?.throughMessageId, 'm1');
  });

  test('valid surrogate pairs and literal replacement characters survive', () {
    const name = 'a\u{1f600}\ufffd';
    final session = routes.attach(name);
    final id = session.issue(name, throughMessageId: name, canMarkRead: true);
    expect(routes.takeIfCurrent(id, 'markRead')?.target, (
      accountId: name,
      chat: name,
      throughMessageId: name,
    ));
  });

  test('overflow evicts the oldest pending action', () {
    final oldest = first.issue('old');
    for (var i = 0; i < NotificationRoutes.maxPending - 1; i++) {
      first.issue('chat-$i');
    }
    final newest = second.issue('new');
    expect(routes.takeIfCurrent(oldest, 'open'), isNull);
    expect(routes.takeIfCurrent(newest, 'open')?.target?.accountId, 'two');
  });
}

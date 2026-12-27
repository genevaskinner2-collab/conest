import 'package:conest/src/account/notification_routes.dart';
import 'package:conest/src/windows_notification_action.dart';
import 'package:flutter_test/flutter_test.dart';

const _first = (accountId: 'one', chat: 'same', throughMessageId: 'm1');
const _second = (accountId: 'two', chat: 'same', throughMessageId: 'm2');

class _Registry implements WindowsNotificationRegistry {
  final entries = <String, WindowsNotificationTarget>{
    'a': _first,
    'b': _second,
  };
  bool revoked = false;
  int calls = 0;

  @override
  WindowsNotificationTarget? takeIfCurrent(
    String notificationId,
    WindowsNotificationAction action,
  ) {
    calls++;
    if (revoked) return null;
    if (notificationId == 'b' && action == WindowsNotificationAction.reply) {
      return null;
    }
    return entries.remove(notificationId);
  }
}

void main() {
  const open = {'notificationId': 'a', 'action': 'open'};
  const read = {'notificationId': 'b', 'action': 'markRead'};
  const reply = {'notificationId': 'a', 'action': 'reply', 'text': ' hi '};

  group('account routes', () {
    late NotificationRoutes routes;
    late NotificationSession issuer;
    late String id;

    setUp(() {
      routes = NotificationRoutes();
      issuer = routes.attach('two');
      id = issuer.issue('same', throughMessageId: 'm2', canMarkRead: true);
    });

    WindowsAccountAction? resolve(Map<String, String> payload) {
      final input = {...payload, 'notificationId': id};
      return WindowsAccountAction.resolve(input, routes);
    }

    test('out-of-order replies retain their own text and target', () {
      WindowsAccountAction pending(String chat, String text) {
        id = issuer.issue(chat, canReply: true);
        return resolve({...reply, 'text': text})!;
      }

      final first = pending('a', ' first ');
      final second = pending('b', 'second');
      final sent = <(String, String?)>[];
      void send(WindowsNotificationIntent intent) {
        expect(intent.action, WindowsNotificationAction.reply);
        sent.add((intent.target.chat, intent.text));
      }

      expect(second.dispatchIfCurrent(issuer, send), isTrue);
      expect(first.dispatchIfCurrent(issuer, send), isTrue);
      expect(first.preview, isNull);
      expect(first.dispatchIfCurrent(issuer, send), isFalse);
      expect(sent, [('b', 'second'), ('a', ' first ')]);
    });

    test('logout invalidates both reply preview and dispatch', () {
      id = issuer.issue('same', canReply: true);
      final result = resolve(reply)!;
      expect(result.preview?.text, ' hi ');
      issuer.close();
      expect(result.preview, isNull);
      expect(result.dispatchIfCurrent(issuer, (_) => fail('stale')), isFalse);
    });

    test('denied reply preserves the original read through dispatch', () {
      final other = routes.attach('one');
      other.issue('same', throughMessageId: 'm1', canReply: true);
      expect(resolve(reply), isNull);
      final result = resolve(read)!;
      expect(result.preview!.target, _second);
      expect(result.preview!.action, WindowsNotificationAction.markRead);
      expect(result.preview!.text, isNull);
      expect(resolve(read), isNull);

      final newer = issuer.issue(
        'same',
        throughMessageId: 'm3',
        canMarkRead: true,
      );
      final calls = <(NotificationRoute, String)>[];
      void dispatch(WindowsNotificationIntent intent) {
        calls.add((intent.target, intent.action.name));
      }

      expect(result.dispatchIfCurrent(other, dispatch), isFalse);
      expect(result.dispatchIfCurrent(issuer, dispatch), isTrue);
      expect(result.dispatchIfCurrent(issuer, dispatch), isFalse);
      expect(calls, [(_second, 'markRead')]);
      final next = routes.takeIfCurrent(newer, 'markRead');
      expect(next?.target?.throughMessageId, 'm3');
    });

    test('a consumed Windows read cannot cross a new login', () {
      final result = resolve(read)!;
      final replacement = routes.attach('two');
      for (final session in [issuer, replacement]) {
        expect(
          result.dispatchIfCurrent(session, (_) => fail('stale')),
          isFalse,
        );
      }
      expect(result.preview, isNull);
      expect(resolve(read), isNull);
    });
  });

  test('an unoffered reply leaves the bound read available', () {
    final handle = Object();
    final actions = <String>[];
    var pending = true;
    Object? take(String id, String action) {
      expect(id, 'b');
      actions.add(action);
      if (!pending || action != 'markRead') return null;
      pending = false;
      return handle;
    }

    WindowsNotificationTarget targetOf(Object value) {
      expect(value, same(handle));
      return _second;
    }

    final denied = {...reply, 'notificationId': 'b'};
    expect(resolveBoundWindowsNotification(denied, take, targetOf), isNull);
    final result = resolveBoundWindowsNotification(read, take, targetOf)!;
    expect(result.handle, same(handle));
    expect(result.intent.target, _second);
    expect(result.intent.action, WindowsNotificationAction.markRead);
    expect(resolveBoundWindowsNotification(read, take, targetOf), isNull);
    expect(actions, ['reply', 'markRead', 'markRead']);
  });

  test('a revoked target cannot expose a consumed handle', () {
    final result = resolveBoundWindowsNotification(
      open,
      (id, action) => Object(),
      (handle) => null,
    );
    expect(result, isNull);
  });

  test('identical chat IDs resolve to the original account and message', () {
    final registry = _Registry();
    final seen = resolveWindowsNotification(read, registry)!;
    expect(seen.action, WindowsNotificationAction.markRead);
    expect(seen.target, _second);
    expect(seen.text, isNull);
    final opened = resolveWindowsNotification(open, registry)!;
    expect(opened.action, WindowsNotificationAction.open);
    expect(opened.target, _first);
  });

  test('reply preserves user text and consumes the ID only once', () {
    final registry = _Registry();
    final result = resolveWindowsNotification(reply, registry)!;
    expect(result.target, _first);
    expect(result.action, WindowsNotificationAction.reply);
    expect(result.text, ' hi ');
    expect(resolveWindowsNotification(reply, registry), isNull);
    expect(resolveWindowsNotification(open, registry), isNull);
  });

  test('broken UTF-16 cannot consume a valid reply', () {
    final registry = _Registry();
    for (final text in ['x\uD800', '\uDC00x', 'a\uD800\uD800b']) {
      final bad = {...reply, 'text': text};
      expect(resolveWindowsNotification(bad, registry), isNull);
    }
    expect(registry.calls, 0);
    final text = '😀' * 2048;
    final valid = {...reply, 'text': text};
    expect(resolveWindowsNotification(valid, registry)?.text, text);
    expect(registry.calls, 1);
  });

  test('invalid notification IDs never reach the registry', () {
    final registry = _Registry();
    for (final id in ['a\u0000b', 'a\nb', 'a\u007fb', 'a\uDC00']) {
      final bad = {...open, 'notificationId': id};
      expect(resolveWindowsNotification(bad, registry), isNull);
    }
    expect(registry.calls, 0);
    expect(resolveWindowsNotification(open, registry)?.target, _first);
  });

  test('a malformed account cannot receive a reply', () {
    final registry = _Registry();
    registry.entries['a'] = (
      accountId: 'one\uD800',
      chat: 'same',
      throughMessageId: 'm1',
    );
    expect(resolveWindowsNotification(reply, registry), isNull);
    expect(resolveWindowsNotification(open, registry), isNull);
    expect(resolveWindowsNotification(read, registry)?.target, _second);
  });

  test('a malformed chat cannot produce an open intent', () {
    final registry = _Registry();
    registry.entries['a'] = (
      accountId: 'one',
      chat: '\uDC00same',
      throughMessageId: null,
    );
    expect(resolveWindowsNotification(open, registry), isNull);
  });

  test('a malformed message ID cannot advance the read boundary', () {
    final registry = _Registry();
    registry.entries['b'] = (
      accountId: 'two',
      chat: 'same',
      throughMessageId: 'm\uD800',
    );
    expect(resolveWindowsNotification(read, registry), isNull);
  });

  test('valid Unicode target IDs are preserved exactly', () {
    final registry = _Registry();
    const target = (
      accountId: 'two😀',
      chat: 'same\ufffd',
      throughMessageId: 'm😀',
    );
    registry.entries['b'] = target;
    expect(resolveWindowsNotification(read, registry)?.target, target);
  });

  test('blank read boundaries cannot produce an intent', () {
    final registry = _Registry();
    registry.entries['b'] = (
      accountId: 'two',
      chat: 'same',
      throughMessageId: '  ',
    );
    expect(resolveWindowsNotification(read, registry), isNull);
  });

  test('an unoffered reply cannot consume the read action', () {
    final registry = _Registry();
    final bad = {...reply, 'notificationId': 'b'};
    expect(resolveWindowsNotification(bad, registry), isNull);
    expect(resolveWindowsNotification(read, registry)?.target, _second);
  });

  test('revocation, replacement and restart never fall back to a chat', () {
    final registry = _Registry()..revoked = true;
    expect(resolveWindowsNotification(reply, registry), isNull);
    registry.revoked = false;
    registry.entries.remove('a');
    expect(resolveWindowsNotification(open, registry), isNull);
    final restarted = _Registry()..entries.clear();
    expect(resolveWindowsNotification(read, restarted), isNull);
  });

  test('mark read requires a specific message boundary', () {
    final registry = _Registry();
    registry.entries['b'] = (
      accountId: 'two',
      chat: 'same',
      throughMessageId: null,
    );
    expect(resolveWindowsNotification(read, registry), isNull);
  });

  test('reject malformed callbacks before accessing the registry', () {
    final registry = _Registry();
    for (final bad in <Object?>[
      null,
      'same',
      {},
      {...open, 'action': 'delete'},
      {...open, 'action': 1},
      {...open, 'notificationId': ''},
      {...open, 'notificationId': ' a'},
      {...open, 'notificationId': 'x' * 129},
      {...open, 'accountId': 'two'},
      {...read, 'throughMessageId': 'newer'},
      {...reply, 'chat': 'other'},
      {...open, 'text': 'unexpected'},
      {'notificationId': 'a', 'action': 'reply'},
      {...reply, 'text': '  '},
      {...reply, 'text': 'x\u0000'},
      {...reply, 'text': 'x' * 4097},
    ]) {
      expect(resolveWindowsNotification(bad, registry), isNull);
    }
    expect(registry.calls, 0);
  });
}

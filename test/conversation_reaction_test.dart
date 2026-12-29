import 'package:conest/src/conversation_reaction.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateTime us(int n) => DateTime.fromMicrosecondsSinceEpoch(n, isUtc: true);
  ReactionChange step({
    bool local = false,
    bool active = true,
    bool present = true,
    bool bound = true,
    bool blocked = false,
    bool deleted = false,
    int previous = 7,
    int offered = 7,
    String emoji = '👍',
  }) => reactionChange(
    local: local,
    present: present,
    deleted: deleted,
    blocked: blocked,
    active: active,
    bound: bound,
    emoji: emoji,
    previous: us(previous),
    offered: us(offered),
  );

  test(
    'a second tap advances the actor clock despite a stalled wall clock',
    () {
      expect(step(local: true), (action: ReactionAction.remove, at: us(8)));
      expect(step(local: true, active: false, offered: 1), (
        action: ReactionAction.add,
        at: us(8),
      ));
      expect(step(local: true, active: false, offered: 10), (
        action: ReactionAction.add,
        at: us(10),
      ));
      expect(
        step(local: true, previous: 8640000000000000000).action,
        ReactionAction.unavailable,
      );
      expect(
        step(local: true, blocked: true).action,
        ReactionAction.unavailable,
      );
      expect(
        step(local: true, present: false).action,
        ReactionAction.unavailable,
      );
      expect(
        step(local: true, emoji: '👍' * 17).action,
        ReactionAction.invalid,
      );
    },
  );

  test('remote controls replay idempotently and require current ownership', () {
    expect(step().action, ReactionAction.ignore);
    expect(step(offered: 4).action, ReactionAction.ignore);
    expect(step(offered: 8).action, ReactionAction.add);
    expect(step(offered: 8, active: false).action, ReactionAction.remove);
    expect(step(offered: 8, deleted: true).action, ReactionAction.ignore);
    expect(step(present: false).action, ReactionAction.hold);
    expect(step(present: false, bound: false).action, ReactionAction.ignore);
  });

  test(
    'hold the latest value per actor and emoji within bounded chat scope',
    () {
      final held = PendingReactions<String>();
      held.remember('a', 'id', 'one', '👍', us(100), 'on');
      held.remember('a', 'id', 'one', '👍', us(99), 'stale');
      held.remember('a', 'id', 'two', '👍', us(90), 'other device');
      held.remember('b', 'id', 'one', '👍', us(105), 'other chat');
      expect(held.take('a', 'id'), ['on', 'other device']);
      expect(held.take('a', 'id'), isEmpty);
      for (var i = 0; i < 140; i++) {
        for (var j = 0; j < 20; j++) {
          held.remember('c', '$i', 'one', '$j', us(j), '$j');
        }
      }
      expect(held.take('b', 'id'), isEmpty);
      expect(held.take('c', '11'), isEmpty);
      expect(held.take('c', '12'), List.generate(16, (i) => '${i + 4}'));
      held.clear();
      expect(held.take('c', '139'), isEmpty);
    },
  );
}

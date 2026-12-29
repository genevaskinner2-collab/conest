import 'dart:io';

import 'package:conest/src/conversation_deletion_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DirectDeletion plan({
    bool bound = true,
    bool active = true,
    bool retiring = false,
    bool known = true,
    bool matches = true,
    bool same = true,
    bool linked = false,
  }) => planDirectDeletion(
    senderBound: bound,
    active: active,
    retiring: retiring,
    present: known,
    matching: matches,
    sameRecord: same,
    linked: linked,
  );

  test('only an authenticated peer may suppress a late arrival', () {
    final expected = Platform.environment['CONEST_DIRECT_DELETION_NATIVE'];
    if (expected != null) {
      expect(nativeDirectDeletionAvailable, expected == '1');
    }
    expect(plan(known: false), DirectDeletion.remember);
    expect(plan(bound: false, known: false), DirectDeletion.ignore);
    expect(plan(matches: false), DirectDeletion.ignore);
    expect(plan(bound: false), DirectDeletion.ignore);
    expect(plan(active: false), DirectDeletion.ignore);
    expect(
      plan(active: false, retiring: true, known: false),
      DirectDeletion.ignore,
    );
  });

  test(
    'a held profile may hide its own exact row without withdrawing work',
    () {
      expect(plan(), DirectDeletion.withdraw);
      expect(plan(same: false), DirectDeletion.remove);
      expect(plan(linked: true), DirectDeletion.remove);
      expect(plan(active: false, retiring: true), DirectDeletion.retire);
      expect(
        plan(active: false, retiring: true, same: false),
        DirectDeletion.ignore,
      );
      expect(plan(retiring: true), DirectDeletion.ignore);
    },
  );
}

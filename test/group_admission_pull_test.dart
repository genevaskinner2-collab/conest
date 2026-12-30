import 'dart:convert';

import 'package:conest/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Map<String, dynamic> pull(String id) => {
    'v': 1,
    'group': id,
    'version': 4,
    'at': DateTime.utc(2026, 12, 30).microsecondsSinceEpoch,
    'proof': 'a' * 64,
    'root': 'b' * 64,
    'owner': 'original',
    'ownerAccount': 'founder',
    'ownerKey': 'public',
    'ownerSigning': 'signing',
    'recipient': 'device',
    'recipientAccount': 'local',
    'recipientKey': 'local-public',
    'recipientSigning': 'local-signing',
    'issuer': 'admin',
    'issuerAccount': 'remote',
    'issuerKey': 'remote-public',
    'issuerSigning': 'remote-signing',
    'pairing': 'pairing-request',
  };

  test('M29 interrupted invitation rows survive only in their vault', () {
    final original = pull('one');
    final rows = [original];
    final snapshot = VaultSnapshot.empty().copyWith(pendingGroupPulls: rows);
    original['proof'] = 'f' * 64;
    rows.clear();
    expect(snapshot.pendingGroupPulls.single, pull('one'));
    final restored = VaultSnapshot.fromJson(
      jsonDecode(jsonEncode(snapshot.toJson())) as Map<String, dynamic>,
    );
    expect(restored.groups, isEmpty);
    expect(restored.pendingGroupPulls, [pull('one')]);
    expect(() => restored.pendingGroupPulls.clear(), throwsUnsupportedError);
    expect(
      () => restored.pendingGroupPulls.single['group'] = 'new',
      throwsUnsupportedError,
    );
    expect(restored.copyWith(clearIdentity: true).pendingGroupPulls, isEmpty);
    expect(
      VaultSnapshot.empty().toJson().containsKey('pendingGroupPulls'),
      isFalse,
    );
  });

  test(
    'M29 recovery keeps the original owner endpoint and reads older rows',
    () {
      final row = {...pull('one'), 'ownerIroh': 'c' * 64};
      final snapshot = VaultSnapshot.empty().copyWith(pendingGroupPulls: [row]);
      final restored = VaultSnapshot.fromJson(
        jsonDecode(jsonEncode(snapshot.toJson())),
      );
      expect(restored.pendingGroupPulls.single['ownerIroh'], 'c' * 64);
      expect(GroupPullDescriptor.read(pull('legacy')), pull('legacy'));
      for (final invalid in ['', 'z' * 64, 'c' * 63, 1, null]) {
        expect(
          GroupPullDescriptor.read({...row, 'ownerIroh': invalid}),
          isNull,
        );
      }
    },
  );

  test(
    'M29 invalid invitation rows cannot displace or rewrite another proof',
    () {
      List<Map<String, dynamic>> decode(Object? raw) => VaultSnapshot.fromJson({
        ...VaultSnapshot.empty().toJson(),
        'pendingGroupPulls': raw,
      }).pendingGroupPulls;
      expect(decode('bad'), isEmpty);
      expect(decode(List.generate(9, (i) => pull('g$i'))), isEmpty);
      expect(
        decode([
          pull('a'),
          {...pull('a'), 'root': 'f' * 64},
          pull('b'),
        ]),
        [pull('b')],
      );
      for (final broken in <Object?>[
        null,
        1,
        {'v': 1},
        {...pull('x'), 'v': 2},
        {...pull('x'), 'proof': 'a' * 63},
        {...pull('x'), 'root': 'Z' * 64},
        {...pull('x'), 'at': -1},
        {...pull('x'), 'version': 0},
        {...pull('x'), 'title': 'untrusted'},
        {...pull('x'), 'issuer': 'device'},
        {...pull('x'), 'issuer': 'original'},
        {...pull('x'), 'issuerKey': 'A' * 513},
        {...pull('x'), 'recipientKey': <String>[]},
        pull('x')..remove('ownerSigning'),
      ]) {
        expect(decode([broken, pull('valid')]), [pull('valid')]);
      }
    },
  );
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/vault_envelope.dart';
import 'package:flutter_test/flutter_test.dart';

// Placed after the oversized field. A speculative pass must stop at its
// budget before visiting this value. Only the full write should reach it.
class _TrailingField {
  bool _visited = false;

  bool toJson() {
    if (_visited) throw StateError('Encoded past the append budget.');
    _visited = true;
    return true;
  }
}

void main() {
  late Directory root;
  late File file;
  late VaultStore store;
  late FileVaultKeyProvider keys;
  late List<ChatMessage> rows;
  Future<void> Function()? beforeFile;
  final me = IdentityRecord.fromJson({
    'accountId': 'account',
    'deviceId': 'device',
    'displayName': 'Laptop',
    'createdAt': '2026-01-02T03:04:05Z',
    'publicKeyBase64': 'key',
    'privateKeyBase64': '',
    'safetyNumber': '',
  });

  ChatMessage row(int i, {String? body}) => ChatMessage(
    id: 'm$i',
    conversationId: 'room',
    senderDeviceId: 'other',
    recipientDeviceId: me.deviceId,
    body: body ?? 'A message $i',
    outbound: false,
    state: DeliveryState.delivered,
    createdAt: me.createdAt.add(Duration(seconds: i)),
  );

  VaultSnapshot image(String draft) => VaultSnapshot.empty().copyWith(
    identity: me,
    conversations: [
      ConversationRecord(
        id: 'room',
        kind: ConversationKind.direct,
        peerDeviceId: 'other',
        messages: rows,
        draft: draft,
      ),
    ],
  );

  Future<String> read(File source) async => utf8.decode(
    await VaultEnvelope.decode(
      await source.readAsBytes(),
      key: await keys.readOrCreateKey(),
    ),
  );

  void checkReuse(bool expected) {
    final eligible =
        VaultStore.appendRowsEnabled && VaultStore.nativeAppendAvailable;
    expect(store.reusedEncodeBytes, expected && eligible ? greaterThan(0) : 0);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vault-append-parity-');
    addTearDown(() async => root.delete(recursive: true));
    file = File('${root.path}/vault');
    keys = FileVaultKeyProvider(
      fileProvider: () async => File('${root.path}/key'),
    );
    beforeFile = null;
    store = VaultStore(
      vaultFileProvider: () async {
        await beforeFile?.call();
        return file;
      },
      keyProvider: keys,
    );
    rows = List.generate(200, (i) => row(i));
  });

  test(
    'queued appends use the preceding published turn and frozen membership',
    () async {
      await store.save(image('initial'));
      final entered = Completer<void>();
      final release = Completer<void>();
      beforeFile = () async {
        beforeFile = null;
        entered.complete();
        await release.future;
      };
      rows.add(row(200, body: '🌍' * 5000));
      final first = image('first');
      final firstText = jsonEncode(first.toJson());
      final one = store.save(first);
      await entered.future;
      rows.add(row(201, body: '🌍\n\u0000\ud800 "messages":[{}]'));
      final second = image('second');
      final secondText = jsonEncode(second.toJson());
      final two = store.save(second);
      rows[0] = row(0, body: 'changed after both calls');
      rows.add(row(202));
      release.complete();
      await Future.wait([one, two]);
      expect(await read(File('${file.path}.bak')), firstText);
      expect(await read(file), secondText);
      checkReuse(true);
      final edited = image('same row IDs');
      await store.save(edited);
      expect(await read(file), jsonEncode(edited.toJson()));
      checkReuse(false);
    },
  );

  for (final body in [true, false]) {
    final field = body ? 'body' : 'metadata';
    test(
      'oversized $field stops the sparse pass and preserves the full snapshot',
      () async {
        await store.save(image('initial'));
        rows.add(row(200));
        await store.save(image('eligible'));
        checkReuse(true);
        final old = await file.readAsBytes();
        // Code units fit the budget, but UTF-8 bytes or JSON escapes do not.
        rows.add(row(201, body: body ? '界' * 720000 : null));
        final full = image(
          'large',
        ).copyWith(seenEnvelopeIds: [if (!body) '\n' * (1 << 20)]);
        final input = full.copyWith(
          pinnedDeviceLists: [
            {'tail': _TrailingField()},
          ],
        );
        await store.save(input);
        final expected = full.copyWith(
          pinnedDeviceLists: [
            {'tail': true},
          ],
        );
        expect(await read(file) == jsonEncode(expected.toJson()), isTrue);
        expect(
          await File('${file.path}.bak').readAsBytes(),
          orderedEquals(old),
        );
        expect(rows, hasLength(202));
        expect(rows.first.id, 'm0');
        expect(rows.last.id, 'm201');
        checkReuse(false);
      },
    );
  }

  test(
    'failed encoding leaves both files intact and drops the pending prefix',
    () async {
      await store.save(image('initial'));
      rows.add(row(200));
      await store.save(image('valid'));
      final backup = File('${file.path}.bak');
      final valid = await file.readAsBytes();
      final prior = await backup.readAsBytes();
      rows.add(row(201));
      final next = image('next');
      final broken = next.copyWith(
        pinnedDeviceLists: [
          {'bad': double.nan},
        ],
      );
      await expectLater(
        store.save(broken),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      checkReuse(false);
      expect(await file.readAsBytes(), orderedEquals(valid));
      expect(await backup.readAsBytes(), orderedEquals(prior));
      await store.save(next);
      checkReuse(false);
      expect(await read(file), jsonEncode(next.toJson()));
      expect(await backup.readAsBytes(), orderedEquals(valid));
    },
  );

  test(
    'path changes and rejected reviews retire even a matching prefix',
    () async {
      await store.save(image('initial'));
      final first = file;
      file = await first.copy('${root.path}/second');
      final held = await file.readAsBytes();
      rows.add(row(200));
      await store.save(image('switched'));
      checkReuse(false);
      expect(await first.readAsBytes(), orderedEquals(held));
      rows.add(row(201));
      await store.save(image('eligible'));
      checkReuse(true);
      final good = await file.readAsBytes();
      rows.add(row(202));
      final next = image('review');
      await expectLater(
        store.saveContactDecision(
          next,
          () => !File('${file.path}.tmp').existsSync(),
        ),
        throwsStateError,
      );
      checkReuse(false);
      expect(await file.readAsBytes(), orderedEquals(good));
      await store.save(next);
      checkReuse(false);
      expect(await read(file), jsonEncode(next.toJson()));
    },
  );

  test(
    'an unauthenticated primary cannot become the prefix or backup',
    () async {
      await store.save(image('initial'));
      final original = await file.readAsBytes();
      rows.add(row(200));
      await store.save(image('valid'));
      final fields =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final data = base64Decode(fields['ciphertextBase64'] as String);
      data[0] ^= 1;
      fields['ciphertextBase64'] = base64Encode(data);
      await file.writeAsString(jsonEncode(fields), flush: true);
      rows.add(row(201));
      final next = image('next');
      await store.save(next);
      checkReuse(false);
      expect(await read(file), jsonEncode(next.toJson()));
      expect(
        await File('${file.path}.bak').readAsBytes(),
        orderedEquals(original),
      );
    },
  );
}

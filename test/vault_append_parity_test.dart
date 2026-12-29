import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:conest/src/conversation_mutation.dart' show SeenLedger;
import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/vault_envelope.dart';
import 'package:flutter_test/flutter_test.dart';

// A sparse attempt must leave custom JSON conversion to the full write,
// regardless of where the field appears relative to an oversized value.
class _SingleUseField {
  bool _visited = false;

  bool toJson() {
    if (_visited) throw StateError('Custom field encoded twice.');
    _visited = true;
    return true;
  }
}

// Lists are visited directly by both Dart JSON encoders. Keep the overflow
// sentinel independent of the sparse encoder's custom conversion guard.
class _TrailingList extends ListBase<bool> {
  final _marker = _SingleUseField();

  @override
  int get length => 1;
  @override
  set length(int value) => throw UnsupportedError('Fixed length');
  @override
  bool operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return _marker.toJson();
  }

  @override
  void operator []=(int index, bool value) =>
      throw UnsupportedError('Read only');
}

class _OneChat extends ListBase<ConversationRecord> {
  _OneChat(this.value);
  final ConversationRecord value;
  bool _read = false;

  @override
  int get length => 1;
  @override
  set length(int value) => throw UnsupportedError('Fixed length');
  @override
  ConversationRecord operator [](int index) {
    RangeError.checkValidIndex(index, this);
    if (_read) throw StateError('Conversation read twice.');
    _read = true;
    return value;
  }

  @override
  void operator []=(int index, ConversationRecord value) =>
      throw UnsupportedError('Read only');
}

class _SingleUseMap extends MapView<String, bool> {
  _SingleUseMap() : super(const {'value': true});
  final _marker = _SingleUseField();

  @override
  void forEach(void Function(String key, bool value) action) {
    _marker.toJson();
    super.forEach(action);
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

  void checkReuse(bool expected, [VaultStore? target]) {
    final eligible =
        VaultStore.appendRowsEnabled && VaultStore.nativeAppendAvailable;
    final reused = (target ?? store).reusedEncodeBytes;
    expect(reused, expected && eligible ? greaterThan(0) : 0);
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
      final ledger = SeenLedger();
      final first = image('first').copyWith(
        seenEnvelopeIds: ledger.observe(['old'], 'first', 2),
        seenMessageDigests: SeenLedger.recordDigest(
          {'old': 'prior'}, 'first', 'proof-1', 2,
        ),
      );
      final firstText = jsonEncode(first.toJson());
      final one = store.save(first);
      await entered.future;
      rows.add(row(201, body: '🌍\n\u0000\ud800 "messages":[{}]'));
      // A FIFO rollover and digest refresh while the first sparse image
      // waits for the file must change neither that image nor its backup.
      final second = image('second').copyWith(
        seenEnvelopeIds: ledger.observe(first.seenEnvelopeIds, 'second', 2),
        seenMessageDigests: SeenLedger.recordDigest(
          first.seenMessageDigests, 'old', 'proof-2', 2,
        ),
      );
      expect(second.seenEnvelopeIds, ['first', 'second']);
      expect(second.seenMessageDigests.keys, ['first', 'old']);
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

  test('eligibility does not read a custom conversation list', () async {
    final current = image('only');
    final snapshot = current.copyWith(
      conversations: _OneChat(current.conversations.single),
    );
    await store.save(snapshot);
    expect(await read(file), jsonEncode(current.toJson()));
    expect(store.hasAppendWitness, isFalse);
  });

  test('interleaved stores keep distinct published prefixes', () async {
    final otherFile = File('${root.path}/other');
    final other = VaultStore(
      vaultFileProvider: () async => otherFile,
      keyProvider: keys,
    );
    final left = rows;
    final right = List.of(rows);
    right[0] = row(0, body: 'other store 🌍');
    for (var turn = 0; turn < 5; turn++) {
      for (final second in [false, true]) {
        rows = second ? right : left;
        if (turn > 0) rows.add(row(199 + turn, body: '$second $turn'));
        final snapshot = image(turn.isEven ? 'a' : '🌍' * 2000);
        final target = second ? other : store;
        await target.save(snapshot);
        final expected = jsonEncode(snapshot.toJson());
        expect(await read(second ? otherFile : file), expected);
        checkReuse(turn > 0, target);
      }
    }
  });

  test('append keeps detached view eligibility and enforces the total limit', () async {
    final backing = rows;
    rows = UnmodifiableListView(backing);
    await store.save(image('first'));
    backing.add(row(200));
    await store.save(image('second'));
    checkReuse(true);
    expect(await read(file), jsonEncode(image('second').toJson()));

    // Each list fits independently. Their combined size rules out a witness.
    final same = image('total');
    final other = ConversationRecord(
      id: 'large',
      kind: ConversationKind.direct,
      peerDeviceId: 'other',
      messages: UnmodifiableListView(List.generate(3900, row)),
    );
    final over = same.copyWith(conversations: [...same.conversations, other]);
    await store.save(over);
    expect(await read(file), jsonEncode(over.toJson()));
    expect(store.hasAppendWitness, isFalse);
  });

  test('append evidence follows the encrypted rotation limit', () async {
    const mib = 1024 * 1024;
    final cap = VaultStore.buffersBackup(2 * mib) ? 2 * mib : mib;
    final eligible =
        VaultStore.appendRowsEnabled && VaultStore.nativeAppendAvailable;
    rows[0] = row(0, body: '');
    await store.save(image('sized'));
    // Pad the retained prefix in whole base64 groups. This leaves less
    // than four envelope bytes spare at either rotation setting.
    final groups = (cap - await file.length()) ~/ 4;
    rows[0] = row(0, body: 'x' * (groups * 3));
    await store.save(image('sized'));
    expect(await file.length(), inInclusiveRange(cap - 3, cap));
    expect(store.hasAppendWitness, eligible);

    // The append itself still fits the Rust assembly budget. Only the
    // resulting encrypted file is too large to reuse on the next save.
    rows.add(row(200));
    await store.save(image('sized'));
    expect(await file.length(), greaterThan(cap));
    checkReuse(true);
    expect(store.hasAppendWitness, isFalse);
    rows.add(row(201));
    await store.save(image('sized'));
    checkReuse(false);
    expect(store.hasAppendWitness, isFalse);
    expect(await read(file) == jsonEncode(image('sized').toJson()), isTrue);

    rows[0] = row(0);
    await store.save(image('small'));
    expect(store.hasAppendWitness, eligible);
    rows.add(row(202));
    await store.save(image('again'));
    checkReuse(true);
  });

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
            {'tail': _TrailingList()},
          ],
        );
        await store.save(input);
        final expected = full.copyWith(
          pinnedDeviceLists: [
            {
              'tail': [true],
            },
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

  for (final oversized in [false, true]) {
    test(
      'custom JSON runs only on the full pass with later overflow=$oversized',
      () async {
        await store.save(image('initial'));
        rows.add(row(200));
        await store.save(image('eligible'));
        checkReuse(true);
        final old = await file.readAsBytes();
        rows.add(row(201));
        final tail = oversized ? '\n' * (1 << 20) : 'small';
        VaultSnapshot withField(Object value) => image('custom').copyWith(
          pinnedDeviceLists: [
            {'first': value, 'tail': tail},
          ],
        );
        await store.save(withField(_SingleUseField()));
        // Even when every byte fits, user code belongs to the full pass.
        checkReuse(false);
        expect(
          await read(file) == jsonEncode(withField(true).toJson()),
          isTrue,
        );
        expect(
          await File('${file.path}.bak').readAsBytes(),
          orderedEquals(old),
        );
      },
    );
  }

  for (final map in [false, true]) {
    for (final overflow in [false, true]) {
      test(
        'custom collection before fallback map=$map overflow=$overflow',
        () async {
          await store.save(image('initial'));
          rows.add(row(200));
          await store.save(image('eligible'));
          checkReuse(true);
          if (!overflow) {
            // Replace the primary with a different authenticated snapshot.
            // The append witness is rejected only after sparse encoding.
            final other = VaultStore(
              vaultFileProvider: () async => file,
              keyProvider: keys,
            );
            await other.save(image('other'));
          }
          final old = await file.readAsBytes();
          rows.add(row(201));
          final tail = overflow ? '\n' * (1 << 20) : 'small';
          VaultSnapshot withField(Object value) => image('custom').copyWith(
            pinnedDeviceLists: [
              {'first': value, 'tail': tail},
            ],
          );
          await store.save(withField(map ? _SingleUseMap() : _TrailingList()));
          checkReuse(false);
          final expected = withField(map ? {'value': true} : [true]);
          expect(await read(file) == jsonEncode(expected.toJson()), isTrue);
          expect(
            await File('${file.path}.bak').readAsBytes(),
            orderedEquals(old),
          );
        },
      );
    }
  }

  test('a message in metadata is not a deferred conversation row', () async {
    await store.save(image('initial'));
    rows.add(row(200));
    final next = image('metadata').copyWith(
      pinnedDeviceLists: [
        {'extra': row(300)},
      ],
    );
    await store.save(next);
    checkReuse(false);
    expect(await read(file), jsonEncode(next.toJson()));
  });

  test('a metadata alias before its deferred row uses one full pass', () async {
    final metadata = <String, Object?>{};
    final owner = me.copyWith(accountUpgrade: metadata);
    await store.save(image('initial').copyWith(identity: owner));
    rows.add(row(200));
    await store.save(image('eligible').copyWith(identity: owner));
    checkReuse(true);
    final extra = row(201);
    rows.add(extra);
    metadata['first'] = extra;
    final next = image('alias').copyWith(identity: owner);
    await store.save(next);
    checkReuse(false);
    expect(await read(file), jsonEncode(next.toJson()));
  });

  test('decoded string views and typed metadata remain eligible', () async {
    final decoded = VaultSnapshot.fromJson(
      jsonDecode(
            jsonEncode(
              image('old')
                  .copyWith(
                    identity: me.copyWith(lanAddresses: ['127.0.0.1']),
                    seenEnvelopeIds: ['seen'],
                  )
                  .toJson(),
            ),
          )
          as Map<String, dynamic>,
    );
    VaultSnapshot current() => decoded.copyWith(
      conversations: image('new').conversations,
      syncQuota: <Object>[
        1,
        'owner',
        3,
        [
          ['key', 1, 2, 3, 4],
        ],
      ],
      historyService: <Object>[
        1,
        'owner',
        {
          'peer': [1, 2],
        },
      ],
      pinnedDeviceLists: [
        {
          'constant': const <String>['value'],
          'fixed': List<int>.filled(3, 1),
        },
      ],
    );
    await store.save(current());
    rows.add(row(200));
    await store.save(current());
    checkReuse(true);
    expect(await read(file), jsonEncode(current().toJson()));
  });

  test('a view over custom metadata never enters the sparse pass', () async {
    await store.save(image('initial'));
    rows.add(row(200));
    VaultSnapshot withViews(Object flags, Object entries) =>
        image('views').copyWith(
          pinnedDeviceLists: [
            {'flags': flags, 'entries': entries},
          ],
        );
    await store.save(
      withViews(
        _TrailingList().cast<bool>(),
        UnmodifiableMapView(_SingleUseMap()),
      ),
    );
    checkReuse(false);
    expect(
      await read(file),
      jsonEncode(withViews([true], {'value': true}).toJson()),
    );
  });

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

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/models.dart';
import 'package:conest/src/storage.dart';
import 'package:conest/src/transfer/file_providers/email_object_io.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_submission.dart';
import 'package:conest/src/transfer/file_providers/xmpp_slot_owner.dart';
import 'package:conest/src/transfer/file_providers/xmpp_slot_request.dart';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart'
    show Chacha20, SecretBox, SecretKey;
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_xmpp_upload.dart';
import 'fake_xmpp_slot.dart';

const _mailbox = 'sender@example.org';
const _other = 'backup@example.org';
final _bytes = Uint8List.fromList([1, 2, 3]);

ProviderDescriptor _offer({
  String recipient = 'peer',
  String object = 'part',
  String provider = 'email',
  int expiresAtMs = 120000,
}) => ProviderDescriptor(
  providerId: provider,
  transferId: 'transfer',
  objectId: object,
  recipientId: recipient,
  length: _bytes.length,
  digest: sha256.convert(_bytes).toString(),
  expiresAtMs: expiresAtMs,
);

VaultSnapshot _snapshot({String mail = _mailbox, String account = 'account'}) =>
    VaultSnapshot.empty().copyWith(
      identity: IdentityRecord.fromJson({
        'accountId': account,
        'deviceId': 'device',
        'displayName': 'Laptop',
        'createdAt': '2026-01-01T12:00:00Z',
        'publicKeyBase64': base64Encode(List.filled(32, 3)),
        'privateKeyBase64': base64Encode(List.filled(32, 4)),
        'safetyNumber': '',
      }),
      carrierAccounts: {
        'deltaChat': {'mail': mail},
      },
    );

class _Keys implements VaultKeyProvider {
  Completer<void>? hold;
  final entered = Completer<void>();

  @override
  Future<List<int>> readOrCreateKey() async {
    if (hold case final gate?) {
      if (!entered.isCompleted) entered.complete();
      await gate.future;
    }
    return List.filled(32, 6);
  }

  @override
  Future<void> clear() async {}
}

/// The trial v1 writer stored an untyped cumulative set of exact digests.
/// Exercise its actual ciphertext envelope and its strict id validation.
class _LegacyEvidence {
  _LegacyEvidence(this.ledger, this.receipt, IdentityRecord identity)
    : owner =
          '${_hash(jsonEncode([identity.deviceId, identity.publicKeyBase64, identity.signingPublicKeyBase64, identity.accountId, identity.accountKeyPublicBase64]))}/${identity.createdAt.microsecondsSinceEpoch}';

  final File ledger;
  final File receipt;
  final String owner;
  final _key = SecretKey(List.filled(32, 6));
  final _cipher = Chacha20.poly1305Aead();

  static String _hash(String value) =>
      sha256.convert(utf8.encode(value)).toString();

  List<int> _aad(bool proof) => utf8.encode(
    'conest.provider.claims.v1/$owner/${proof ? "receipt" : "set"}',
  );

  Future<List> _open(File file, {required bool proof}) async {
    final box = SecretBox.fromConcatenation(
      base64Decode(await file.readAsString()),
      nonceLength: 12,
      macLength: 16,
    );
    final raw = await _cipher.decrypt(box, secretKey: _key, aad: _aad(proof));
    return jsonDecode(utf8.decode(raw)) as List;
  }

  Future<void> _write(File file, Object value, {required bool proof}) async {
    final box = await _cipher.encrypt(
      utf8.encode(jsonEncode(value)),
      secretKey: _key,
      aad: _aad(proof),
    );
    await file.writeAsString(base64Encode(box.concatenation()), flush: true);
  }

  Future<bool> reserve(ProviderDescriptor offer) async {
    final entries = (await _open(ledger, proof: false)).cast<String>();
    final pattern = RegExp(r'^[a-f0-9]{64}$');
    if (entries.isEmpty ||
        entries.length > 1024 ||
        entries.toSet().length != entries.length ||
        entries.any((row) => row.length != 64 || !pattern.hasMatch(row))) {
      return false;
    }
    final proof = await _open(receipt, proof: true);
    expect(proof, [entries.length, _hash(entries.join())]);
    final id = _hash(jsonEncode([_mailbox, offer.binding]));
    if (entries.contains(id)) return false;
    final next = [...entries, id];
    await _write(ledger, next, proof: false);
    await _write(receipt, [next.length, _hash(next.join())], proof: true);
    return true;
  }
}

class _Account implements AccountSmtp, ProviderAccess {
  _Account(this.offer);
  final ProviderDescriptor offer;
  @override
  String mailbox = _mailbox;
  @override
  Object incarnation = Object();
  bool permitted = true;
  bool loseAck = false;
  int now = 1000;
  int issued = 0;
  Completer<void>? pace;
  Completer<void>? reply;
  final waiting = Completer<void>();
  final dispatched = Completer<void>();

  @override
  String get recipientId => offer.recipientId;
  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      descriptor.binding == offer.binding;
  @override
  bool allowsRetention(ProviderDescriptor descriptor) => permitted;
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;
  @override
  bool permits(ProviderDescriptor descriptor) =>
      permitted && descriptor.binding == offer.binding;

  @override
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled) async =>
      Uint8List.fromList([11, ...sealed]);

  @override
  Future<void> submit(
    Uint8List message,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    if (!waiting.isCompleted) waiting.complete();
    if (pace case final gate?) await gate.future;
    if (!authorize()) return;
    issued++;
    if (!dispatched.isCompleted) dispatched.complete();
    if (reply case final gate?) await gate.future;
    if (loseAck) throw StateError('Acknowledgement lost');
  }

  ProviderSubmission attach(ProviderReservations claims, {String? scope}) =>
      ProviderSubmission.vaultEmail(
        descriptor: offer,
        account: this,
        reservations: claims,
        access: this,
        transferScope: scope,
        nowMs: () => now,
      );
}

void main() {
  late Directory root;
  late File vault;
  late File ledger;
  late File receipt;
  late VaultStore store;
  late VaultSnapshot saved;
  late ProviderDescriptor offer;
  late _Keys keys;

  VaultStore open({bool trial = true, File? retained}) => VaultStore(
    enableProviderReservationTrial: trial,
    requiredProviderReceipt: retained,
    vaultFileProvider: () async => vault,
    keyProvider: keys,
  );

  ProviderReservations owner([String mail = _mailbox]) =>
      store.providerReservationsFor(saved.identity!, mail)!;

  Future<void> initialize() async {
    await store.load();
    await store.save(saved);
    expect(await store.initializeProviderReservations(), isTrue);
    expect(await store.initializeProviderReservations(), isFalse);
    expect(await owner().hasClaim(offer), isFalse);
  }

  Future<void> reopen({File? retained}) async {
    store = open(retained: retained);
    saved = await store.load();
  }

  Future<bool> claim(ProviderDescriptor d) =>
      owner().reserve(d, Completer<void>().future, permitted: () => true);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('conest-provider-');
    vault = File('${root.path}/vault');
    ledger = File('${vault.path}.provider-claims');
    receipt = File('${vault.path}.provider-recovery');
    keys = _Keys();
    store = open();
    saved = _snapshot();
    offer = _offer();
  });
  tearDown(() => root.delete(recursive: true));

  group('M53 vault reservation', () {
    for (final sent in [true, false]) {
      for (final shift in [-1, 60000]) {
        test(
          'SMTP keeps uncertainty on a $shift ms clock change, sent=$sent',
          () async {
            await initialize();
            final gate = Completer<void>();
            final account = _Account(offer)
              ..pace = sent ? null : gate
              ..reply = sent ? gate : null;
            final pending = account.attach(owner()).send(_bytes);
            try {
              await (sent ? account.dispatched : account.waiting).future
                  .timeout(const Duration(seconds: 5));
              account.now += shift;
            } finally {
              gate.complete();
            }
            expect(await pending, MailSubmission.uncertain);
            expect(account.issued, sent ? 1 : 0);
            await reopen();
            expect(await owner().inspect(offer), ProviderClaimState.uncertain);
            final fresh = _Account(offer);
            expect(
              await fresh.attach(owner()).send(_bytes),
              MailSubmission.uncertain,
            );
            expect(fresh.issued, 0);
          },
        );
      }
    }

    test(
      'v1 exact claims survive upgrade without assuming a renewed offer is new',
      () async {
        await initialize();
        final legacy = _LegacyEvidence(ledger, receipt, saved.identity!);
        expect(await legacy.reserve(offer), isTrue);
        final original = await ledger.readAsBytes();
        final proof = await receipt.readAsBytes();
        await reopen();
        expect(await owner().inspect(offer), ProviderClaimState.uncertain);
        expect(
          await owner().inspect(offer, scope: 'd' * 64),
          ProviderClaimState.otherBinding,
        );
        expect(await claim(offer), isFalse);
        final renewed = _offer(expiresAtMs: 180000);
        expect(await owner().inspect(renewed), isNull);
        final smtp = _Account(renewed);
        expect(
          await smtp.attach(owner()).send(_bytes),
          MailSubmission.uncertain,
        );
        expect(smtp.issued, 0);
        expect(await claim(_offer(object: 'not-indexed')), isFalse);
        await store.save(saved);
        expect(await ledger.readAsBytes(), original);
        expect(await receipt.readAsBytes(), proof);
        // The unmodified v1 writer still recognizes its original claim.
        expect(await legacy.reserve(offer), isFalse);
        await reopen();
        expect(await owner().inspect(renewed), isNull);
      },
    );

    test(
      'a downgraded v1 writer rejects indexed evidence without mutating it',
      () async {
        await initialize();
        final enrolled = await receipt.copy('${root.path}/enrollment');
        final legacy = _LegacyEvidence(ledger, receipt, saved.identity!);
        expect(await claim(offer), isTrue);
        final original = await ledger.readAsBytes();
        final proof = await receipt.readAsBytes();
        final renewed = _offer(expiresAtMs: 180000);
        expect(await legacy.reserve(renewed), isFalse);
        expect(await ledger.readAsBytes(), original);
        expect(await receipt.readAsBytes(), proof);
        await reopen(retained: enrolled);
        expect(await owner().inspect(renewed), ProviderClaimState.otherBinding);
        expect(await owner().inspect(offer), ProviderClaimState.uncertain);
        expect(await claim(_offer(object: 'another')), isTrue);
        expect(await legacy.reserve(renewed), isFalse);
      },
    );

    group('XMPP slot', () {
      late SlotSession session;
      final direct = _offer(provider: 'xmpp');
      late _Account access;
      late int puts;

      ProviderReservations claims() => store.xmppProviderReservationsFor(
        saved.identity!,
        session.jid,
        session.resource,
      )!;

      XmppSlotRequest submit({ProviderReservations? reservations}) =>
          XmppSlotRequest.vault(
            descriptor: direct,
            owner: XmppSlotOwner.pin(session.client)!,
            access: access,
            reservations: reservations ?? claims(),
            allowsOrigin: (origin) => origin == SlotSession.origin,
            nowMs: () => access.now,
          );

      Future<void> put(
        Uri target,
        Map<String, String> headers,
        Uint8List bytes,
        Future<void> stop,
        bool Function() authorize,
      ) async {
        expect(await claims().hasClaim(direct), isTrue);
        expect(target.query, 'uploadonly=1');
        expect(authorize(), isTrue);
        expect(bytes, _bytes);
        expect(headers, isEmpty);
        puts++;
      }

      setUp(() async {
        session = SlotSession();
        addTearDown(session.client.stop);
        access = _Account(direct)..now = 10;
        puts = 0;
        saved = saved.copyWith(
          carrierAccounts: {
            ...saved.carrierAccounts,
            'xmppChats': {'jid': session.jid, 'resource': session.resource},
          },
        );
        await initialize();
        await session.discover();
      });

      for (final status in [200, 201, 204, 202, 302, 307, 401, 503]) {
        test(
          'the single HTTPS PUT accepts explicit success only ($status)',
          () async {
            final http = FakeXmppUpload()..putStatus = status;
            final attempt = submit();
            final accepted = const [200, 201, 204].contains(status);
            expect(
              await http.run(() => attempt.submit(_bytes)),
              accepted ? SlotSession.get : null,
            );
            expect(
              http.putUrl.toString(),
              '${SlotSession.origin}/upload?uploadonly=1',
            );
            expect(http.puts, 1);
            expect(http.stored, _bytes);
            expect(http.opened, 1);
            expect(http.closed, 1);
            expect(attempt.uncertain, !accepted);
            await reopen();
            expect(
              await claims().inspect(direct),
              accepted
                  ? ProviderClaimState.accepted
                  : ProviderClaimState.uncertain,
            );
            expect(await http.run(() => submit().submit(_bytes)), isNull);
            expect(session.slots, 1);
            expect(http.puts, 1);
          },
        );
      }

      for (final sent in [true, false]) {
        for (final shift in [-1, 60000]) {
          test(
            'XMPP keeps uncertainty on a $shift ms clock change, sent=$sent',
            () async {
              final gate = Completer<void>();
              final http = FakeXmppUpload()
                ..waitBeforePut = sent ? null : gate
                ..waitAfterPut = sent ? gate : null;
              final attempt = submit();
              final pending = http.run(() => attempt.submit(_bytes));
              try {
                await (sent ? http.submitted : http.opening).future.timeout(
                  const Duration(seconds: 5),
                );
                access.now += shift;
              } finally {
                gate.complete();
              }
              expect(await pending, isNull);
              expect(http.puts, sent ? 1 : 0);
              expect(http.closed, 1);
              expect(attempt.uncertain, isTrue);
              await reopen();
              expect(
                await claims().inspect(direct),
                ProviderClaimState.uncertain,
              );
              expect(await http.run(() => submit().submit(_bytes)), isNull);
              expect(http.puts, sent ? 1 : 0);
              expect(session.slots, 1);
            },
          );
        }

        test(
          'cancellation closes the client during a paused PUT (sent=$sent)',
          () async {
            final gate = Completer<void>();
            final http = FakeXmppUpload()
              ..waitBeforePut = sent ? null : gate
              ..waitAfterPut = sent ? gate : null;
            final attempt = submit();
            final response = http.run(() => attempt.submit(_bytes));
            await (sent ? http.submitted : http.opening).future.timeout(
              const Duration(seconds: 5),
            );
            attempt.cancel();
            expect(await response.timeout(const Duration(seconds: 1)), isNull);
            expect(http.closed, 1);
            gate.complete();
            await Future<void>.delayed(Duration.zero);
            expect(http.puts, sent ? 1 : 0);
            expect(http.closed, 1);
            expect(attempt.uncertain, isTrue);
            await reopen();
            expect(
              await claims().inspect(direct),
              ProviderClaimState.uncertain,
            );
            expect(await http.run(() => submit().submit(_bytes)), isNull);
            expect(session.slots, 1);
          },
        );
      }

      test(
        'one claim admits one negotiation and only the GET reference',
        () async {
          final a = submit();
          final b = submit();
          final results = await Future.wait([
            a.upload(_bytes, put),
            b.upload(_bytes, put),
          ]);
          expect(results, unorderedEquals([SlotSession.get, null]));
          expect([a.uncertain, b.uncertain], unorderedEquals([false, true]));
          expect(puts, 1);
          expect(session.slots, 1);
          await reopen();
          expect(await claims().inspect(direct), ProviderClaimState.accepted);
          final renewed = _offer(provider: 'xmpp', expiresAtMs: 130000);
          expect(
            await claims().inspect(renewed),
            ProviderClaimState.otherBinding,
          );
          expect(
            await claims().reserve(
              renewed,
              Completer<void>().future,
              permitted: () => true,
            ),
            isFalse,
          );
          await session.discover();
          final again = submit();
          expect(await again.upload(_bytes, put), isNull);
          expect(again.uncertain, isTrue);
          expect(session.slots, 1);
          expect(puts, 1);
        },
      );

      test(
        'wrong account, stale discovery or refused retention cannot reserve',
        () async {
          final stale = submit();
          await session.discover();
          expect(await stale.upload(_bytes, put), isNull);
          expect(
            await submit(reservations: owner()).upload(_bytes, put),
            isNull,
          );
          access.permitted = false;
          expect(await submit().upload(_bytes, put), isNull);
          access.permitted = true;
          session.limit = 2;
          await session.discover();
          expect(await submit().upload(_bytes, put), isNull);
          session.limit = 3;
          session.formType = 'unrelated-form';
          await session.discover();
          expect(XmppSlotOwner.pin(session.client), isNull);
          session.limit = null;
          await session.discover();
          expect(XmppSlotOwner.pin(session.client), isNull);
          expect(await claims().hasClaim(direct), isFalse);
          expect(session.slots, 0);
          expect(puts, 0);
        },
      );

      test('cancellation during the IQ retires the pending upload', () async {
        session.wait = Completer<void>();
        final pending = submit();
        final result = pending.upload(_bytes, put);
        await session.entered.future.timeout(const Duration(seconds: 5));
        expect(await claims().hasClaim(direct), isTrue);
        pending.cancel();
        expect(await result, isNull);
        expect(pending.uncertain, isTrue);
        session.wait!.complete();
        await reopen();
        expect(await claims().inspect(direct), ProviderClaimState.uncertain);
        expect(await submit().upload(_bytes, put), isNull);
        expect(session.slots, 1);
        expect(puts, 0);
      });

      for (final stage in ['cancel', 'restart', 'revoke', 'lost response']) {
        test(
          '$stage preserves uncertainty and suppresses publication',
          () async {
            final pending = submit();
            final result = await pending.upload(_bytes, (
              target,
              headers,
              bytes,
              stop,
              authorize,
            ) async {
              if (stage == 'cancel') pending.cancel();
              if (stage == 'restart') await session.discover();
              if (stage == 'revoke') access.permitted = false;
              if (stage == 'lost response') {
                await put(target, headers, bytes, stop, authorize);
                throw StateError('Lost response from $target');
              }
              expect(authorize(), isFalse);
            });
            expect(result, isNull);
            expect(pending.uncertain, isTrue);
            access.permitted = true;
            await reopen();
            expect(await claims().hasClaim(direct), isTrue);
            expect(await submit().upload(_bytes, put), isNull);
            expect(session.slots, 1);
            expect(puts, stage == 'lost response' ? 1 : 0);
          },
        );
      }
    });

    test('a changed XMPP login retires only its own handle', () async {
      const bare = _mailbox;
      const resource = 'desktop';
      VaultSnapshot withChats(String jid, String id) => saved.copyWith(
        carrierAccounts: {
          ...saved.carrierAccounts,
          'xmppChats': {'jid': jid, 'resource': id},
        },
      );
      await initialize();
      final smtp = owner();
      final piece = _offer(provider: 'xmpp');
      ProviderReservations? xmpp(String jid, String id) =>
          store.xmppProviderReservationsFor(saved.identity!, jid, id);
      expect(xmpp(bare, resource), isNull);
      final snapshot = withChats(bare, resource);
      keys.hold = Completer<void>();
      final writing = store.save(snapshot);
      await keys.entered.future.timeout(const Duration(seconds: 5));
      snapshot.carrierAccounts['xmppChats']!['jid'] = _other;
      snapshot.carrierAccounts['xmppChats']!['resource'] = 'another';
      keys.hold!.complete();
      await writing;
      final client = xmpp(bare, resource)!;
      expect(smtp.currentFor(_mailbox), isTrue);
      expect(client.currentFor(_mailbox), isFalse);
      expect(smtp.currentXmpp(bare, resource), isFalse);
      expect(client.currentXmpp(bare.toUpperCase(), resource), isTrue);
      expect(client.currentXmpp(bare, 'another'), isFalse);
      expect(await smtp.hasClaim(piece), isNull);
      expect(await client.hasClaim(offer), isNull);
      expect(await claim(offer), isTrue);
      expect(await client.hasClaim(piece), isFalse);
      expect(
        await client.reserve(
          piece,
          Completer<void>().future,
          permitted: () => true,
        ),
        isTrue,
      );
      await store.save(withChats(_other, resource));
      expect(client.currentXmpp(bare, resource), isFalse);
      expect(await xmpp(_other, resource)!.hasClaim(piece), isFalse);
      await store.save(withChats(bare, 'laptop'));
      expect(await xmpp(bare, 'laptop')!.hasClaim(piece), isTrue);
      await store.save(withChats(bare, resource));
      expect(client.currentXmpp(bare, resource), isFalse);
      expect(smtp.currentFor(_mailbox), isTrue);
      await reopen();
      expect(await owner().hasClaim(offer), isTrue);
      expect(await xmpp(bare, resource)!.hasClaim(piece), isTrue);
    });

    test(
      'an existing unmarked vault cannot claim a fresh enrollment',
      () async {
        final old = open(trial: false);
        await old.save(saved);
        expect(await old.initializeProviderReservations(), isFalse);
        expect(old.providerReservationsFor(saved.identity!, _mailbox), isNull);
        await reopen();
        expect(await store.initializeProviderReservations(), isFalse);
        expect(await owner().hasClaim(offer), isNull);
        final account = _Account(offer);
        expect(
          await account.attach(owner()).send(_bytes),
          MailSubmission.uncertain,
        );
        expect(account.issued, 0);
        expect(await ledger.exists(), isFalse);
      },
    );

    test(
      'concurrent SMTP sessions win once and never imply delivery',
      () async {
        await initialize();
        final a = _Account(offer);
        final b = _Account(offer);
        final results = await Future.wait([
          a.attach(owner()).send(_bytes),
          b.attach(owner()).send(_bytes),
        ]);
        expect(
          results,
          unorderedEquals([MailSubmission.accepted, MailSubmission.uncertain]),
        );
        expect(a.issued + b.issued, 1);
        expect(await owner().hasClaim(offer), isTrue);
        for (final file in [ledger, receipt]) {
          final sealed = await file.readAsString();
          expect(sealed, isNot(contains(_mailbox)));
          expect(sealed, isNot(contains(offer.binding)));
          expect(sealed, isNot(contains(offer.digest)));
        }
        await reopen();
        final again = _Account(offer);
        expect(
          await again.attach(owner()).send(_bytes),
          MailSubmission.uncertain,
        );
        expect(again.issued, 0);
        expect(await claim(_offer(recipient: 'other')), isTrue);
        expect(await claim(_offer(object: 'another')), isTrue);
      },
    );

    test('lost acknowledgement survives recovery of an older backup', () async {
      await initialize();
      await store.save(saved);
      final smtp = _Account(offer)..loseAck = true;
      expect(await smtp.attach(owner()).send(_bytes), MailSubmission.uncertain);
      expect(smtp.issued, 1);
      await vault.writeAsString('incomplete');
      await reopen();
      expect(await owner().hasClaim(offer), isTrue);
      expect(await owner().inspect(offer), ProviderClaimState.uncertain);
      expect(await claim(offer), isFalse);
      final renewed = _offer(expiresAtMs: 150000);
      final retry = _Account(renewed);
      expect(await owner().inspect(renewed), ProviderClaimState.otherBinding);
      expect(
        await retry.attach(owner()).send(_bytes),
        MailSubmission.uncertain,
      );
      expect(retry.issued, 0);
      expect(await claim(_offer(object: 'next')), isTrue);
    });

    test(
      'a known handoff remains distinct from a renewed offer or changed pairing',
      () async {
        await initialize();
        final scope = 'a' * 64;
        final smtp = _Account(offer);
        expect(
          await smtp.attach(owner(), scope: scope).send(_bytes),
          MailSubmission.accepted,
        );
        await reopen();
        expect(
          await owner().inspect(offer, scope: scope),
          ProviderClaimState.accepted,
        );
        expect(
          await owner().inspect(offer, scope: 'b' * 64),
          ProviderClaimState.otherBinding,
        );
        expect(await owner().inspect(offer, scope: 'bad'), isNull);
        expect(
          await owner().inspect(_offer(expiresAtMs: 140000), scope: scope),
          ProviderClaimState.otherBinding,
        );
        expect(
          await owner().inspect(_offer(recipient: 'other'), scope: scope),
          ProviderClaimState.available,
        );
        expect(
          await smtp.attach(owner(), scope: 'b' * 64).send(_bytes),
          MailSubmission.uncertain,
        );
        expect(smtp.issued, 1);
      },
    );

    test(
      'a retired actor cannot record acceptance on a replacement mailbox',
      () async {
        await initialize();
        final original = await owner().claim(
          offer,
          Completer<void>().future,
          permitted: () => true,
        );
        expect(original, isNotNull);
        await store.save(_snapshot(mail: _other));
        await store.save(saved);
        expect(await original!.acknowledge(permitted: () => true), isFalse);
        expect(await owner().inspect(offer), ProviderClaimState.uncertain);
        expect(await original.acknowledge(permitted: () => true), isFalse);
        expect(await claim(offer), isFalse);
      },
    );

    test(
      'a blocked acceptance write preserves the uncertainty after revocation',
      () async {
        await initialize();
        final claim = await owner().claim(
          offer,
          Completer<void>().future,
          permitted: () => true,
        );
        keys.hold = Completer<void>();
        var consent = true;
        final write = claim!.acknowledge(permitted: () => consent);
        await keys.entered.future.timeout(const Duration(seconds: 5));
        consent = false;
        keys.hold!.complete();
        expect(await write, isFalse);
        await reopen();
        expect(await owner().inspect(offer), ProviderClaimState.uncertain);
      },
    );

    test('cancellation while publishing retains the flushed intent', () async {
      await initialize();
      final stop = Completer<void>();
      var checks = 0;
      final won = await owner().reserve(
        offer,
        stop.future,
        permitted: () {
          if (++checks == 2) scheduleMicrotask(stop.complete);
          return true;
        },
      );
      expect(won, isFalse);
      await reopen();
      expect(await owner().hasClaim(offer), isTrue);
      expect(await claim(offer), isFalse);
    });

    for (final reason in ['cancel', 'session', 'mailbox', 'reload', 'clear']) {
      test('a paced attempt cannot outlive $reason', () async {
        await initialize();
        final claims = owner();
        final out = _Account(offer)..pace = Completer<void>();
        final attempt = out.attach(claims);
        final result = attempt.send(_bytes);
        await out.waiting.future.timeout(const Duration(seconds: 5));
        expect(await claims.hasClaim(offer), isTrue);
        switch (reason) {
          case 'cancel':
            attempt.cancel();
          case 'session':
            out.incarnation = Object();
          case 'mailbox':
            await store.save(_snapshot(mail: _other));
            await store.save(saved);
          case 'reload':
            await store.load();
          case 'clear':
            await store.clear();
        }
        out.pace!.complete();
        expect(await result, MailSubmission.uncertain);
        expect(out.issued, 0);
        if (reason == 'clear') {
          expect(await ledger.exists(), isFalse);
          expect(await receipt.exists(), isFalse);
          expect(await claims.hasClaim(offer), isNull);
        } else {
          await reopen();
          expect(await claim(offer), isFalse);
        }
      });
    }

    test('the queued save pins the mailbox it actually commits', () async {
      await initialize();
      final prior = owner();
      final next = _snapshot(mail: _other);
      keys.hold = Completer<void>();
      final writing = store.save(next);
      await keys.entered.future.timeout(const Duration(seconds: 5));
      next.carrierAccounts['deltaChat']!['mail'] = _mailbox;
      next.carrierAccounts['deltaChat'] = {'mail': 'third@example.org'};
      final queued = prior.reserve(
        offer,
        Completer<void>().future,
        permitted: () => true,
      );
      keys.hold!.complete();
      await writing;
      expect(await queued, isFalse);
      expect(prior.currentFor(_mailbox), isFalse);
      expect(owner(_other).currentFor(_other), isTrue);
      expect(await owner(_other).hasClaim(offer), isFalse);
      await reopen();
      expect(saved.carrierAccounts['deltaChat']!['mail'], _other);
      expect(store.providerReservationsFor(saved.identity!, _mailbox), isNull);
    });

    test('isolation follows mailbox and profile across restart', () async {
      await initialize();
      expect(await claim(offer), isTrue);
      expect(await owner(_mailbox.toUpperCase()).hasClaim(offer), isTrue);
      await store.save(_snapshot(mail: _other));
      expect(await owner(_other).hasClaim(offer), isFalse);
      final foreign = _Account(offer);
      expect(
        await foreign.attach(owner(_other)).send(_bytes),
        MailSubmission.skipped,
      );
      expect(foreign.issued, 0);
      foreign.mailbox = _other;
      expect(
        await foreign.attach(owner(_other)).send(_bytes),
        MailSubmission.accepted,
      );
      await store.save(_snapshot(account: 'changed'));
      await reopen();
      expect(await owner().hasClaim(offer), isNull);
      expect(await claim(offer), isFalse);
      expect(await store.initializeProviderReservations(), isFalse);
      await store.save(_snapshot());
      await reopen();
      expect(await owner().hasClaim(offer), isTrue);
    });

    for (final fault in [
      'claims missing',
      'receipt missing',
      'corrupt',
      'oversize',
      'partial',
    ]) {
      test('$fault closes only the submission owner', () async {
        await initialize();
        expect(await claim(offer), isTrue);
        switch (fault) {
          case 'claims missing':
            await ledger.delete();
          case 'receipt missing':
            await receipt.delete();
          case 'corrupt':
            await ledger.writeAsString('broken');
          case 'oversize':
            await ledger.writeAsString('a' * (96 * 1024 + 1));
          case 'partial':
            await File('${receipt.path}.tmp').writeAsString('partial');
        }
        await reopen();
        expect(saved.identity!.deviceId, 'device');
        expect(await owner().hasClaim(offer), isNull);
        expect(await claim(_offer(object: 'next')), isFalse);
        expect(await store.initializeProviderReservations(), isFalse);
        await store.save(saved);
      });
    }

    test('a newer intent from a replacement gap is recovered once', () async {
      await initialize();
      final first = await ledger.readAsBytes();
      final oldReceipt = await receipt.readAsBytes();
      expect(await claim(offer), isTrue);
      await ledger.rename('${ledger.path}.tmp');
      await File('${ledger.path}.replace-old').writeAsBytes(first);
      await receipt.writeAsBytes(oldReceipt);
      await reopen();
      expect(await owner().hasClaim(offer), isTrue);
      expect(await ledger.exists(), isTrue);
      expect(await File('${ledger.path}.tmp').exists(), isFalse);
      await reopen();
      expect(await claim(offer), isFalse);
    });

    for (final retained in [false, true]) {
      test('rejects a stale set with retained receipt $retained', () async {
        await initialize();
        final initial = await ledger.readAsBytes();
        final empty = await receipt.readAsBytes();
        expect(await claim(offer), isTrue);
        final proof = await receipt.copy('${root.path}/independent');
        await ledger.writeAsBytes(initial);
        if (retained) await receipt.writeAsBytes(empty);
        await reopen(retained: retained ? proof : null);
        expect(await owner().hasClaim(offer), isNull);
        expect(await claim(offer), isFalse);
        expect(await store.initializeProviderReservations(), isFalse);
      });
    }

    test(
      'a matching retained proof admits only cumulative extensions',
      () async {
        await initialize();
        expect(await claim(offer), isTrue);
        final proof = await receipt.copy('${root.path}/independent');
        await reopen(retained: proof);
        expect(await owner().hasClaim(offer), isTrue);
        expect(await claim(_offer(object: 'next')), isTrue);
        await reopen(retained: proof);
        expect(await owner().hasClaim(_offer(object: 'next')), isTrue);
        await proof.delete();
        expect(await owner().hasClaim(offer), isNull);
        expect(await claim(_offer(object: 'other')), isFalse);
      },
    );

    test('admission stays bounded behind a blocked vault write', () async {
      await initialize();
      keys.hold = Completer<void>();
      final first = claim(offer);
      await keys.entered.future.timeout(const Duration(seconds: 5));
      final queued = [for (var i = 1; i < 8; i++) claim(offer)];
      final overflow = await claim(
        _offer(object: 'next'),
      ).timeout(const Duration(seconds: 1));
      expect(overflow, isFalse);
      keys.hold!.complete();
      expect(await first, isTrue);
      expect(await Future.wait(queued), everyElement(isFalse));
      expect(await owner().hasClaim(_offer(object: 'next')), isFalse);
    });
  });
}

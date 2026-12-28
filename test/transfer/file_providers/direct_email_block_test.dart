import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conest/src/attachment_block_worker.dart';
import 'package:conest/src/email/carrier_mail.dart';
import 'package:conest/src/messenger_controller.dart';
import 'package:conest/src/models.dart';
import 'package:conest/src/transfer/file_providers/email_object_io.dart';
import 'package:conest/src/transfer/file_providers/provider.dart';
import 'package:conest/src/transfer/file_providers/provider_session.dart';
import 'package:conest/src/transfer/file_providers/xmpp_slot_owner.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_xmpp_slot.dart';

final _epoch = DateTime.utc(2026);
const _blockSize = 128 * 1024;
final _plain = Uint8List(_blockSize)..last = 29;
final _key = Uint8List(32)..first = 18;
final _prefix = Uint8List(16)..last = 7;

AttachmentDescriptor _file({
  String id = 'file',
  int count = 1,
  int blockSize = _blockSize,
  int size = _blockSize,
  String? hash,
  String? key,
}) => AttachmentDescriptor(
  id: id,
  fileName: 'piece.bin',
  mimeType: 'application/octet-stream',
  sizeBytes: size,
  chunkSize: blockSize,
  chunkCount: count,
  chunkHashes: const [],
  encryptionKeyBase64: key ?? base64Encode(_key),
  noncePrefixBase64: base64Encode(_prefix),
  fileHashBase64: hash ?? base64Encode(sha256.convert(_plain).bytes),
  createdAt: _epoch,
);

// Construct the sender's v2 fixture independently of the receiving code.
Future<Uint8List> _seal(
  AttachmentBlockWorker worker,
  AttachmentDescriptor file, {
  int index = 0,
}) async {
  final aad = utf8.encode(
    jsonEncode({
      'version': 2,
      'attachmentId': file.id,
      'fileHashBase64': file.fileHashBase64,
      'sizeBytes': file.sizeBytes,
      'blockSize': file.chunkSize,
      'index': index,
      'plaintextLength': _plain.length,
    }),
  );
  final nonce = Uint8List(24)..setAll(0, _prefix);
  ByteData.sublistView(nonce).setUint64(16, index);
  return (await worker.encrypt(
    key: _key,
    nonce: nonce,
    aad: aad,
    plaintext: _plain,
  )).ciphertext;
}

DirectEmailTransfer _binding({
  AttachmentDescriptor? file,
  bool own = false,
  bool linked = false,
  String? chat,
  String recipient = 'local',
  String? groupEvent,
  String peer = 'sender',
  bool differentMessage = false,
}) {
  final attachment = file ?? _file();
  return (
    sender: ContactRecord(
      accountId: 'contact',
      deviceId: 'sender',
      alias: 'Sender',
      displayName: 'Sender',
      bio: '',
      relayCapable: false,
      publicKeyBase64: base64Encode(Uint8List(32)..last = 12),
      signingPublicKeyBase64: base64Encode(Uint8List(32)..last = 13),
      routeHints: const [],
      safetyNumber: 'test',
      trustedAt: _epoch,
      ownDevice: own,
      accountAnchorDeviceId: linked ? 'anchor' : null,
    ),
    message: ChatMessage(
      id: 'message',
      conversationId: 'conv-local-sender',
      senderDeviceId: 'sender',
      recipientDeviceId: recipient,
      body: '',
      outbound: false,
      state: DeliveryState.pending,
      createdAt: _epoch,
      groupHistoryEventId: groupEvent,
      attachment: differentMessage ? _file() : attachment,
    ),
    transfer: TransferSession(
      id: attachment.id,
      attachment: attachment,
      peerDeviceIds: [peer],
      state: TransferState.transferring,
      completedChunks: const [],
      createdAt: _epoch,
      updatedAt: _epoch,
      direction: TransferDirection.inbound,
      sourceKind: TransferSourceKind.partialFile,
      relativePath: 'partial/file',
      messageId: 'message',
      chatDeviceId: chat,
    ),
  );
}

final class _Owner implements ProviderAccess {
  _Owner(this.approved, this.live);

  final ProviderDescriptor approved;
  DirectEmailTransfer? live;
  void Function()? onCheck;
  bool signed = true;
  bool consent = true;
  @override
  String recipientId = 'local';

  DirectEmailTransfer? current(ProviderDescriptor d) {
    onCheck?.call();
    return approved.binding == d.binding ? live : null;
  }

  @override
  bool authenticates(ProviderDescriptor d) =>
      signed && d.binding == approved.binding;
  @override
  bool allowsRetention(ProviderDescriptor descriptor) => consent;
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      true;
}

final class _Inbox implements ObjectImap {
  _Inbox(this.offer, this.sealed);
  final ProviderDescriptor offer;
  final Uint8List sealed;
  @override
  Object incarnation = Object();
  @override
  Object selection = Object();
  final queued = Completer<void>();
  Completer<void>? turn;
  int reads = 0;
  Future<void>? stop;

  @override
  bool permits(ProviderDescriptor descriptor) =>
      descriptor.binding == offer.binding;

  @override
  Future<Uint8List?> peek(
    int maxBytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    expectSync(maxBytes, maxCarrierMailBytes);
    stop = cancelled;
    queued.complete();
    await turn?.future;
    if (!authorize()) return null;
    reads++;
    return Uint8List(sealed.length + 1)..setAll(1, sealed);
  }

  @override
  Future<Uint8List?> decode(
    Uint8List message,
    int maxBytes,
    Future<void> cancelled,
  ) async {
    expectSync(maxBytes, sealed.length);
    expectSync(cancelled, same(stop));
    if (message.first != 0 || message.length != maxBytes + 1) return null;
    return Uint8List.sublistView(message, 1);
  }
}

// Delay the start or the return of the actual worker operation.
final class _Worker extends AttachmentBlockWorker {
  Completer<void>? gate;
  Completer<void>? before;
  bool started = false;
  final verified = Completer<void>();

  @override
  Future<Uint8List> decrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List ciphertext,
    required Uint8List expectedHash,
  }) async {
    started = true;
    if (before != null) await before!.future;
    final bytes = await super.decrypt(
      key: key,
      nonce: nonce,
      aad: aad,
      ciphertext: ciphertext,
      expectedHash: expectedHash,
    );
    verified.complete();
    await gate?.future;
    return bytes;
  }
}

void main() {
  late Uint8List sealed;
  late _Worker worker;
  late ProviderDescriptor offer;
  late _Inbox imap;
  late _Owner owner;
  late DirectEmailTransfer binding;
  late int now;

  setUpAll(() async {
    final sender = AttachmentBlockWorker();
    try {
      sealed = await _seal(sender, _file());
    } finally {
      sender.close();
    }
  });

  void prepare(
    DirectEmailTransfer source, {
    Uint8List? bytes,
    bool group = false,
    String provider = 'email',
  }) {
    now = _epoch.millisecondsSinceEpoch;
    final payload = bytes ?? sealed;
    offer = ProviderDescriptor(
      providerId: provider,
      transferId: 'file',
      objectId: 'opaque',
      recipientId: 'local',
      length: payload.length,
      digest: sha256.convert(payload).toString(),
      expiresAtMs: now + 60000,
      groupId: group ? 'group' : null,
      membershipId: group ? 'membership' : null,
    );
    binding = source;
    imap = _Inbox(offer, payload);
    owner = _Owner(offer, source);
  }

  DirectEmailBlockRead reader() => DirectEmailBlockRead(
    descriptor: offer,
    imap: imap,
    access: owner,
    binding: binding,
    current: owner.current,
    worker: worker,
    nowMs: () => now,
  );

  setUp(() {
    worker = _Worker();
    addTearDown(worker.close);
    prepare(_binding());
  });

  for (final outcome in ['verified', 'wrong file', 'retired account']) {
    test('direct XMPP block $outcome after the slot digest matches', () async {
      final login = SlotSession(limit: sealed.length);
      addTearDown(login.client.stop);
      await login.discover();
      final file = outcome == 'wrong file'
          ? _file(hash: base64Encode(Uint8List(32)))
          : _file();
      prepare(_binding(file: file), provider: 'xmpp');
      final client = SlotClient();
      client.request.response.body = Stream.value(sealed);
      final read = DirectProviderBlockRead.retained(
        descriptor: offer,
        source: RetainedProviderSource.xmpp(
          owner: XmppSlotOwner.pin(login.client)!,
          slot: SlotSession.get,
          authenticatesSlot: (url, descriptor) =>
              url == SlotSession.get && descriptor.binding == offer.binding,
          newClient: () => client,
        ),
        access: owner,
        binding: binding,
        current: owner.current,
        worker: worker,
        nowMs: () => now,
      );
      if (outcome == 'retired account') worker.gate = Completer<void>();
      final pending = read.fetch();
      if (outcome == 'retired account') {
        await worker.verified.future.timeout(const Duration(seconds: 5));
        await login.discover();
        worker.gate!.complete();
      }
      expect(await pending, outcome == 'verified' ? _plain : isNull);
      expect(client.closed, isTrue);
      expect(client.opens, 1);
      expect(worker.started, isTrue);
      expect(await read.fetch(), isNull);
      expect(binding.transfer.completedChunks, isEmpty);
      expect(binding.message.state, DeliveryState.pending);
    });
  }

  test(
    'one authorized v2 block opens once and leaves the partial unchanged',
    () async {
      final read = reader();
      final pending = read.fetch();
      expect(await read.fetch(), isNull);
      expect(await pending, _plain);
      expect(await read.fetch(), isNull);
      expect(imap.reads, 1);
      expect(worker.verified.isCompleted, isTrue);
      expect(binding.transfer.completedChunks, isEmpty);
      expect(binding.message.state, DeliveryState.pending);
    },
  );

  test('refuses other owners and sources before queuing', () async {
    for (final source in [
      _binding(own: true),
      _binding(linked: true),
      _binding(chat: 'contact'),
      _binding(recipient: 'other'),
      _binding(groupEvent: 'group-event'),
      _binding(peer: 'other'),
      _binding(differentMessage: true),
    ]) {
      prepare(source);
      expect(await reader().fetch(), isNull);
      expect(imap.queued.isCompleted, isFalse);
    }
    prepare(_binding(), group: true);
    expect(await reader().fetch(), isNull);
    expect(imap.queued.isCompleted, isFalse);
  });

  test('requires an admitted live partial with no relay offer', () async {
    final (:sender, :message, :transfer) = binding;
    for (final item in [
      transfer.copyWith(relayBlobOffer: {'attachmentId': 'file'}),
      transfer.copyWith(automaticAdmission: true),
      transfer.copyWith(state: TransferState.pending),
      transfer.copyWith(pausedByMe: true),
      transfer.copyWith(pausedByPeer: true),
      transfer.copyWith(completedChunks: [0]),
      transfer.copyWith(storageReserveBlocked: true),
    ]) {
      prepare((sender: sender, message: message, transfer: item));
      expect(await reader().fetch(), isNull);
      expect(imap.queued.isCompleted, isFalse);
    }
    prepare((
      sender: sender,
      message: message.copyWith(deleted: true),
      transfer: transfer,
    ));
    expect(await reader().fetch(), isNull);
    expect(imap.queued.isCompleted, isFalse);
  });

  test('checks direct block geometry before touching IMAP', () async {
    for (final file in [
      _file(id: 'another'),
      _file(blockSize: 1024 * 1024),
      _file(count: 2),
      _file(size: _blockSize - 1),
      _file(size: _blockSize + 1),
      _file(key: 'invalid'),
      _file(hash: 'x' * 44),
    ]) {
      prepare(_binding(file: file));
      expect(await reader().fetch(), isNull);
      expect(imap.queued.isCompleted, isFalse);
    }
  });

  test(
    'even a permitted ciphertext must open under the exact v2 proof',
    () async {
      final wrongHash = _file(hash: base64Encode(Uint8List(32)));
      for (final (source, bytes) in [
        (_binding(), await _seal(worker, _file(id: 'other'))),
        (_binding(), await _seal(worker, _file(), index: 1)),
        (_binding(file: wrongHash), await _seal(worker, wrongHash)),
        (_binding(), Uint8List.fromList(sealed)..last ^= 1),
      ]) {
        prepare(source, bytes: bytes);
        expect(await reader().fetch(), isNull);
        expect(imap.reads, 1);
        expect(worker.verified.isCompleted, isFalse);
      }
    },
  );

  test(
    'a reentrant owner may cancel, but cannot claim a second read',
    () async {
      final read = reader();
      late Future<Uint8List?> nested;
      owner.onCheck = () {
        owner.onCheck = null;
        nested = read.fetch();
        read.cancel();
      };
      expect(await read.fetch(), isNull);
      expect(await nested, isNull);
      expect(imap.queued.isCompleted, isFalse);
    },
  );

  testWidgets('the read deadline also releases a stalled worker turn', (
    tester,
  ) async {
    prepare(_binding(file: _file(size: 4)), bytes: Uint8List(20));
    final gate = worker.before = Completer<void>();
    final read = reader();
    final pending = read.fetch();
    await tester.pump();
    expect(worker.started, isTrue);
    await tester.pump(const Duration(seconds: 60));
    expect(await pending, isNull);
    gate.completeError(StateError('worker retired'));
    await tester.pump();
    expect(await read.fetch(), isNull);
  });

  final changes = <String, void Function()>{
    'withdrawn offer': () => owner.live = null,
    'replaced transfer': () => owner.live = (
      sender: binding.sender,
      message: binding.message,
      transfer: binding.transfer.copyWith(),
    ),
    'replaced message': () => owner.live = (
      sender: binding.sender,
      message: binding.message.copyWith(),
      transfer: binding.transfer,
    ),
    'replaced sender': () => owner.live = (
      sender: binding.sender.copyWith(publicKeyBase64: 'changed'),
      message: binding.message,
      transfer: binding.transfer,
    ),
    'signature': () => owner.signed = false,
    'recipient': () => owner.recipientId = 'someoneElse',
    'consent': () => owner.consent = false,
    'mailbox': () => imap.selection = Object(),
    'expiry': () => now = offer.expiresAtMs,
    'cancellation': () {},
  };
  for (final entry in changes.entries) {
    for (final duringRead in [true, false]) {
      test(
        'rejects ${entry.key} while waiting for ${duringRead ? "IMAP" : "worker"}',
        () async {
          final gate = Completer<void>();
          if (duringRead) {
            imap.turn = gate;
          } else {
            worker.gate = gate;
          }
          final read = reader();
          final pending = read.fetch();
          await (duringRead ? imap.queued.future : worker.verified.future);
          if (entry.key == 'cancellation') {
            read.cancel();
            expect(await pending, isNull);
            gate.completeError(StateError('late'));
            await Future<void>.delayed(Duration.zero);
          } else {
            entry.value();
            gate.complete();
            expect(await pending, isNull);
          }
          expect(imap.reads, duringRead ? 0 : 1);
          expect(await read.fetch(), isNull);
        },
      );
    }
  }
}

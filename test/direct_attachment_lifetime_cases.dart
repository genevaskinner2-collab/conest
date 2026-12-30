part of 'messenger_controller_test.dart';

// The real copy isolate opens the temporary spool before requesting these
// bytes. Only send ports cross the isolate boundary.
class _HeldDirectSource extends StagedAttachment {
  _HeldDirectSource(this.started)
    : super(
        id: 'held',
        fileName: 'held.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 4,
        bytes: Uint8List.fromList([1, 2, 3, 4]),
      );

  final SendPort started;

  @override
  Stream<List<int>> openRead() async* {
    final release = ReceivePort();
    try {
      started.send(release.sendPort);
      if (await release.first.timeout(const Duration(seconds: 15)) != true) {
        throw const FileSystemException('Interrupted source');
      }
      yield* super.openRead();
    } finally {
      release.close();
    }
  }
}

class _DirectLifetimeVault extends _MemoryVaultStore {
  bool retired = false;
  bool published = false;

  @override
  Future<void> save(VaultSnapshot snapshot) async {
    if (retired &&
        snapshot.conversations.any(
          (chat) => chat.messages.any(_liveDirectAttachment),
        )) {
      published = true;
    }
    await super.save(snapshot);
  }
}

bool _liveDirectAttachment(ChatMessage message) =>
    message.attachment != null &&
    !message.deleted &&
    message.state != DeliveryState.canceled;

class _HeldDirectOffer extends _KeepingAdapter {
  _HeldDirectOffer()
    : super(kind: TransportKind.iroh, path: TransportPathKind.direct);

  final entered = Completer<void>();
  final release = Completer<void>();
  int offers = 0;

  @override
  Future<DeliveryReceipt> sendEnvelope({
    required TransportPeer peer,
    required RouteCandidate route,
    required TransportEnvelope envelope,
  }) async {
    final json = jsonDecode(utf8.decode(envelope.bytes)) as Map;
    final offer = json['kind'] == 'attachment_offer';
    if (offer) {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    envelope.beforeHandoff?.call();
    if (offer) offers++;
    return super.sendEnvelope(peer: peer, route: route, envelope: envelope);
  }
}

void registerDirectAttachmentLifetimeCases() {
  group('Direct attachment lifetime at offer handoff', () {
    late MessengerController alice;
    late MessengerController bob;
    late _DelayedVaultStore vault;
    late _HeldDirectOffer adapter;
    late Directory root;
    late ContactRecord peer;
    late String invite;

    Future<void> start({VaultSnapshot? saved}) async {
      vault = _DelayedVaultStore();
      if (saved != null) await vault.save(saved);
      adapter = _HeldDirectOffer();
      final transport = adapter;
      alice = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Alice',
        vaultStore: vault,
        createIdentity: saved == null,
        attachmentRootProvider: () async => root,
        transportRegistryFactory: (_) async => TransportRegistry([transport]),
      );
      final controller = alice;
      addTearDown(() {
        if (!transport.release.isCompleted) transport.release.complete();
        if (identical(controller, alice)) controller.dispose();
      });
    }

    Future<void> restart({
      void Function(Map<String, dynamic>)? editSchedule,
      void Function(Map<String, dynamic>, Map<String, dynamic>)? edit,
    }) async {
      await alice.flushPendingChanges();
      final raw = jsonEncode(vault._snapshot.toJson());
      final json = jsonDecode(raw) as Map<String, dynamic>;
      if (edit != null) {
        final session =
            (json['transferSessions'] as List).single as Map<String, dynamic>;
        expect(session['recipientBinding'], isA<String>());
        edit(session, json);
      }
      if (editSchedule != null) {
        final entry =
            (json['scheduledMessages'] as List).single as Map<String, dynamic>;
        expect(entry['recipientBinding'], isNotEmpty);
        editSchedule(entry);
      }
      final saved = VaultSnapshot.fromJson(json);
      final old = adapter;
      alice.dispose();
      if (!old.release.isCompleted) old.release.complete();
      await start(saved: saved);
      expect(alice.identity!.deviceId, saved.identity!.deviceId);
      expect(alice.contacts.single.deviceId, peer.deviceId);
    }

    setUp(() async {
      root = _tempDirRemovedAfterTest('conest-direct-offer-');
      bob = await _createController(
        relayClient: _FakeRelayClient(),
        displayName: 'Bob',
      );
      addTearDown(bob.dispose);
      await start();
      await alice.updateGlobalConnectivity(_irohOnlyConnectivity);
      invite = (await bob.buildInvite()).encodePayload();
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: invite,
        codephrase: '',
      );
      peer = alice.contacts.single;
    });

    Future<String> prepare() async {
      await alice.sendAttachmentSource(
        contact: peer,
        source: StagedAttachment(
          id: 'offer',
          fileName: 'offer.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: 4,
          bytes: Uint8List.fromList([1, 2, 3, 4]),
        ),
        cleanMetadata: false,
      );
      return vault._snapshot.transferSessions.single.id;
    }

    Future<void> acceptNewRequest() async {
      final original = peer.pairingRequestId!;
      final me = bob.identity!;
      final target = alice.savedMessagesContact!;
      final crypto = CryptoService(identityProvider: () => me);
      Future<RelayEnvelope> request({required bool response}) =>
          crypto.encryptPayloadEnvelope(
            kind: 'contact_exchange',
            messageId: response ? 'approved' : 'profile',
            conversationId: 'contact-exchange-${target.deviceId}',
            senderAccountId: me.accountId,
            senderDeviceId: me.deviceId,
            recipientDeviceId: target.deviceId,
            contact: target,
            plaintext: jsonEncode({
              'exchangeVersion': 2,
              'invitePayload': invite,
              if (response) 'pairingResponse': 'accepted',
              'pairingRequestId': 'paired-again',
              'retiredPairingRequestIds': [original],
            }),
          );
      // Explicit replies are tied to the request we actually made.
      await alice.processEnvelopesForTesting([
        await request(response: true),
      ], failOnProcessingError: true);
      expect(alice.contacts.single.pairingRequestId, original);
      expect(alice.contacts.single.canSendOutbound, isFalse);
      expect(adapter.entered.isCompleted, isFalse);
      // The authenticated profile carries the peer's current request ID.
      await alice.processEnvelopesForTesting([
        await request(response: false),
      ], failOnProcessingError: true);
      final accepted = alice.contacts.single;
      expect(accepted.pairingRequestId, 'paired-again');
      expect(accepted.canSendOutbound, isTrue);
      expect(accepted.trustedAt, peer.trustedAt);
    }

    Future<ScheduledMessage> schedule({bool saved = false}) async {
      await alice.acceptContactPairingForTesting(peer.deviceId);
      peer = alice.contacts.single;
      return alice.scheduleAttachment(
        contact: saved ? alice.savedMessagesContact! : peer,
        source: StagedAttachment(
          id: 'later',
          fileName: 'later.bin',
          mimeType: 'application/octet-stream',
          sizeBytes: 4,
          bytes: Uint8List.fromList([1, 2, 3, 4]),
        ),
        scheduledAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      );
    }

    for (final change in ['same', 'legacy', 'malformed', 'replacement']) {
      test('scheduled lifetime after restart $change', () async {
        final entry = await schedule();
        final copy = File(p.join(root.path, entry.attachmentPath!));
        await alice.editScheduledMessage(entry.id, 'new caption');
        await restart(
          editSchedule: (json) {
            expect(json['recipientBinding'], entry.recipientBinding);
            if (change == 'legacy') json.remove('recipientBinding');
            if (change == 'malformed') json['recipientBinding'] = null;
          },
        );
        expect(await copy.exists(), isTrue);
        if (change == 'replacement') {
          await alice.setContactSigningKeyForTesting(
            peer.deviceId,
            base64Encode(List.filled(32, 7)),
          );
        }
        adapter.release.complete();
        await alice.sendScheduledMessageNow(entry.id);
        final result = alice.scheduledMessages.single;
        expect(result.body, 'new caption');
        if (change == 'same' || change == 'legacy') {
          expect(
            result.state,
            ScheduledMessageState.sent,
            reason: result.failureReason,
          );
          expect(result.recipientBinding, entry.recipientBinding);
          expect(await copy.exists(), isFalse);
          await _waitForIroh(() => adapter.offers == 1);
        } else {
          expect(result.state, ScheduledMessageState.blocked);
          expect(await copy.exists(), isTrue);
          expect(
            alice.messagesFor(peer.deviceId).where(_liveDirectAttachment),
            isEmpty,
          );
          expect(adapter.entered.isCompleted, isFalse);
          await alice.cancelScheduledMessage(entry.id);
          expect(await copy.exists(), isFalse);
        }
      });
    }

    test(
      'scheduled lifetime keeps the private copy on canceled preparation',
      () async {
        final entry = await schedule();
        final copy = File(p.join(root.path, entry.attachmentPath!));
        var interrupted = false;
        void retire() {
          if (interrupted ||
              !vault._snapshot.transferSessions.any(
                (session) => session.state == TransferState.preparing,
              )) {
            return;
          }
          interrupted = true;
          unawaited(
            alice.setContactSigningKeyForTesting(
              peer.deviceId,
              base64Encode(List.filled(32, 7)),
            ),
          );
        }

        alice.addListener(retire);
        await alice.sendScheduledMessageNow(entry.id);
        alice.removeListener(retire);
        expect(interrupted, isTrue);
        expect(
          alice.scheduledMessages.single.state,
          ScheduledMessageState.blocked,
        );
        expect(
          vault._snapshot.scheduledMessages.single.state,
          ScheduledMessageState.blocked,
        );
        expect(await copy.readAsBytes(), [1, 2, 3, 4]);
        expect(adapter.entered.isCompleted, isFalse);
        expect(
          alice.messagesFor(peer.deviceId).where(_liveDirectAttachment),
          isEmpty,
        );
      },
    );

    for (final replaced in [false, true]) {
      test(
        'scheduled publication keeps an uncommitted file private, changed=$replaced',
        () async {
          await alice.acceptContactPairingForTesting(peer.deviceId);
          peer = alice.contacts.single;
          await alice.flushPendingChanges();
          final started = vault.writeStarted = Completer<void>();
          final release = vault.releaseWrite = Completer<void>();
          final result = alice.scheduleAttachment(
            contact: peer,
            source: StagedAttachment(
              id: 'later',
              fileName: 'later.bin',
              mimeType: 'application/octet-stream',
              sizeBytes: 4,
              bytes: Uint8List.fromList([1, 2, 3, 4]),
            ),
            scheduledAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
          );
          late final bool visible;
          try {
            await started.future.timeout(const Duration(seconds: 5));
            visible = alice.scheduledMessages.isNotEmpty;
            if (replaced) {
              await alice.setContactSigningKeyForTesting(
                peer.deviceId,
                base64Encode(List.filled(32, 7)),
              );
            }
          } finally {
            release.complete();
          }
          if (replaced) {
            await expectLater(result, throwsStateError);
            expect(alice.scheduledMessages, isEmpty);
            expect(vault._snapshot.scheduledMessages, isEmpty);
            expect(
              await Directory(p.join(root.path, 'scheduled')).list().toList(),
              isEmpty,
            );
          } else {
            final entry = await result;
            expect(alice.scheduledMessages.single.id, entry.id);
            expect(vault._snapshot.scheduledMessages.single.id, entry.id);
          }
          expect(visible, isFalse);
          expect(adapter.entered.isCompleted, isFalse);
        },
      );
    }

    test('scheduled lifetime rolls back only a rejected write', () async {
      final first = await schedule();
      final kept = File(p.join(root.path, first.attachmentPath!));
      await alice.flushPendingChanges();
      vault.failSaves = true;
      try {
        await expectLater(
          alice.scheduleAttachment(
            contact: peer,
            source: StagedAttachment(
              id: 'rejected',
              fileName: 'bad.bin',
              mimeType: 'application/octet-stream',
              sizeBytes: 1,
              bytes: Uint8List.fromList([5]),
            ),
            scheduledAt: first.scheduledAtUtc,
          ),
          throwsA(isA<FileSystemException>()),
        );
      } finally {
        vault.failSaves = false;
      }
      expect(alice.scheduledMessages.single.id, first.id);
      expect((await kept.parent.list().toList()).single.path, kept.path);
      expect(await kept.readAsBytes(), [1, 2, 3, 4]);
    });

    test(
      'scheduled lifetime recovers Saved after cache commit without a transfer',
      () async {
        final entry = await schedule(saved: true);
        final copy = File(p.join(root.path, entry.attachmentPath!));
        await alice.sendScheduledMessageNow(entry.id);
        expect(
          alice.scheduledMessages.single.state,
          ScheduledMessageState.sent,
        );
        expect(await copy.exists(), isFalse);
        await copy.writeAsBytes([1, 2, 3, 4]);
        await restart(
          editSchedule: (json) {
            json['state'] = ScheduledMessageState.sending.name;
            json.remove('outgoingMessageId');
          },
        );
        expect(
          alice.scheduledMessages.single.state,
          ScheduledMessageState.sent,
        );
        expect(await copy.exists(), isFalse);
        expect(
          alice
              .messagesFor(alice.identity!.deviceId)
              .where(_liveDirectAttachment)
              .single
              .id,
          entry.id,
        );
        expect(adapter.entered.isCompleted, isFalse);
      },
    );

    for (final preparing in [true, false]) {
      test(
        'scheduled recovery separates preparation from a queued file preparing=$preparing',
        () async {
          final entry = await schedule();
          await alice.sendScheduledMessageNow(entry.id);
          await adapter.entered.future.timeout(const Duration(seconds: 5));
          final copy = File(p.join(root.path, entry.attachmentPath!));
          await copy.writeAsBytes([1, 2, 3, 4]);
          await restart(
            editSchedule: (json) {
              json['state'] = ScheduledMessageState.sending.name;
              json.remove('outgoingMessageId');
            },
            edit: (session, json) {
              if (preparing) session['state'] = TransferState.preparing.name;
            },
          );
          final result = alice.scheduledMessages.single;
          expect(await copy.exists(), preparing);
          if (preparing) {
            expect(result.state, ScheduledMessageState.waiting);
            expect(vault._snapshot.transferSessions, isEmpty);
            expect(
              alice.messagesFor(peer.deviceId).where(_liveDirectAttachment),
              isEmpty,
            );
            await alice.sendScheduledMessageNow(entry.id);
            expect(
              alice.scheduledMessages.single.state,
              ScheduledMessageState.sent,
            );
          } else {
            expect(result.state, ScheduledMessageState.sent);
          }
          expect(vault._snapshot.transferSessions.single.messageId, entry.id);
          expect(
            alice
                .messagesFor(peer.deviceId)
                .where(_liveDirectAttachment)
                .single
                .id,
            entry.id,
          );
          expect(await copy.exists(), isFalse);
        },
      );
    }

    test(
      'scheduled recovery recognizes a verified promotion before restart',
      () async {
        final entry = await schedule();
        await alice.sendScheduledMessageNow(entry.id);
        await adapter.entered.future.timeout(const Duration(seconds: 5));
        final copy = File(p.join(root.path, entry.attachmentPath!));
        await copy.writeAsBytes([1, 2, 3, 4]);
        final session = vault._snapshot.transferSessions.single;
        final key = attachmentStorageKey(
          'sha256:${session.attachment.fileHashBase64}',
        );
        final cache = await File(
          p.join(root.path, session.relativePath),
        ).rename(p.join(root.path, 'cache', key));
        await restart(
          editSchedule: (json) {
            json['state'] = ScheduledMessageState.sending.name;
            json.remove('outgoingMessageId');
          },
        );
        expect(
          alice.scheduledMessages.single.state,
          ScheduledMessageState.sent,
        );
        expect(await copy.exists(), isFalse);
        expect(await cache.readAsBytes(), [1, 2, 3, 4]);
        expect(alice.attachmentAvailableLocally(session.id), isTrue);
      },
    );

    for (final saved in [false, true]) {
      for (final damaged in [false, true]) {
        test(
          'scheduled recovery preserves staged bytes after storage loss saved=$saved damaged=$damaged',
          () async {
            final entry = await schedule(saved: saved);
            await alice.sendScheduledMessageNow(entry.id);
            if (!saved) {
              await adapter.entered.future.timeout(const Duration(seconds: 5));
            }
            final copy = File(p.join(root.path, entry.attachmentPath!));
            await copy.writeAsBytes([1, 2, 3, 4]);
            final directory = Directory(
              p.join(root.path, saved ? 'cache' : 'spool'),
            );
            final file =
                await directory.list().where((item) => item is File).single
                    as File;
            expect(await file.readAsBytes(), [1, 2, 3, 4]);
            if (damaged) {
              await file.writeAsBytes([4, 3, 2, 1]);
            } else {
              await file.delete();
            }
            await restart(
              editSchedule: (json) {
                json['state'] = ScheduledMessageState.sending.name;
                json.remove('outgoingMessageId');
              },
            );
            expect(
              alice.scheduledMessages.single.state,
              ScheduledMessageState.blocked,
            );
            expect(
              vault._snapshot.scheduledMessages.single.state,
              ScheduledMessageState.blocked,
            );
            expect(await copy.readAsBytes(), [1, 2, 3, 4]);
            expect(adapter.entered.isCompleted, isFalse);
            if (!saved) {
              expect(
                vault._snapshot.transferSessions.single.state,
                TransferState.canceled,
              );
            }
            await alice.sendScheduledMessageNow(entry.id);
            expect(
              alice.scheduledMessages.single.state,
              ScheduledMessageState.sent,
            );
            expect(await copy.exists(), isFalse);
            final peerId = saved ? alice.identity!.deviceId : peer.deviceId;
            final live = alice
                .messagesFor(peerId)
                .where(_liveDirectAttachment)
                .single;
            expect(live.id, entry.id);
            final restored = saved
                ? file
                : File(
                    p.join(
                      root.path,
                      vault._snapshot.transferSessions
                          .singleWhere((s) => s.id == live.attachment!.id)
                          .relativePath,
                    ),
                  );
            expect(await restored.readAsBytes(), [1, 2, 3, 4]);
          },
        );
      }
    }

    test(
      'scheduled recovery keeps a queued file when the peer was replaced',
      () async {
        final entry = await schedule();
        await alice.sendScheduledMessageNow(entry.id);
        await adapter.entered.future.timeout(const Duration(seconds: 5));
        final copy = File(p.join(root.path, entry.attachmentPath!));
        await copy.writeAsBytes([1, 2, 3, 4]);
        await restart(
          editSchedule: (json) {
            json['state'] = ScheduledMessageState.sending.name;
            json.remove('outgoingMessageId');
          },
          edit: (session, json) {
            final replacement = peer.copyWith(
              signingPublicKeyBase64: base64Encode(List.filled(32, 7)),
            );
            (json['contacts'] as List)[0] = replacement.toJson();
          },
        );
        expect(
          alice.contacts.single.signingPublicKeyBase64,
          isNot(peer.signingPublicKeyBase64),
        );
        expect(adapter.entered.isCompleted, isFalse);
        expect(
          alice.scheduledMessages.single.state,
          ScheduledMessageState.blocked,
        );
        expect(await copy.readAsBytes(), [1, 2, 3, 4]);
        expect(
          vault._snapshot.transferSessions.single.state,
          TransferState.canceled,
        );
        expect(
          alice.messagesFor(peer.deviceId).where(_liveDirectAttachment),
          isEmpty,
        );
      },
    );

    for (final stopped in [TransferState.canceled, TransferState.failed]) {
      test(
        'scheduled recovery never requeues a ${stopped.name} file',
        () async {
          final entry = await schedule();
          await alice.sendScheduledMessageNow(entry.id);
          await adapter.entered.future.timeout(const Duration(seconds: 5));
          final copy = File(p.join(root.path, entry.attachmentPath!));
          await copy.writeAsBytes([1, 2, 3, 4]);
          await restart(
            editSchedule: (json) {
              json['state'] = ScheduledMessageState.sending.name;
              json.remove('outgoingMessageId');
            },
            edit: (session, json) {
              session['state'] = stopped.name;
              final parent = (json['conversations'] as List)
                  .expand((chat) => chat['messages'] as List)
                  .singleWhere((message) => message['id'] == entry.id);
              parent['state'] = stopped.name;
            },
          );
          expect(
            alice.scheduledMessages.single.state,
            ScheduledMessageState.blocked,
          );
          expect(
            vault._snapshot.scheduledMessages.single.state,
            ScheduledMessageState.blocked,
          );
          expect(await copy.readAsBytes(), [1, 2, 3, 4]);
          expect(adapter.entered.isCompleted, isFalse);
        },
      );
    }

    test('scheduled recovery ignores an outbox id in another chat', () async {
      final item = await alice.scheduleTextMessage(
        kind: ConversationKind.direct,
        conversationId: alice.identity!.deviceId,
        body: 'Only saved here',
        scheduledAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      );
      await alice.sendMessage(contact: peer, body: 'Different conversation');
      await alice.flushPendingChanges();
      final raw =
          jsonDecode(jsonEncode(vault._snapshot.toJson()))
              as Map<String, dynamic>;
      (raw['scheduledMessages'] as List).single['state'] =
          ScheduledMessageState.sending.name;
      final other = (raw['conversations'] as List)
          .expand((chat) => chat['messages'] as List)
          .singleWhere(
            (message) => message['body'] == 'Different conversation',
          );
      other['id'] = item.id;
      alice.dispose();
      await start(saved: VaultSnapshot.fromJson(raw));
      expect(
        alice.scheduledMessages.single.state,
        ScheduledMessageState.waiting,
      );
      expect(
        alice
            .messagesFor(peer.deviceId)
            .singleWhere((m) => m.id == item.id)
            .body,
        'Different conversation',
      );
    });

    for (final legacy in [true, false]) {
      test(
        'a different local device cannot resume or retry an offer legacy=$legacy',
        () async {
          await alice.acceptContactPairingForTesting(peer.deviceId);
          peer = alice.contacts.single;
          final id = await prepare();
          await adapter.entered.future.timeout(const Duration(seconds: 5));
          final files = Directory(p.join(root.path, 'spool'));
          final source =
              await files.list().where((item) => item is File).single as File;
          await restart(
            edit: (session, json) {
              if (legacy) session.remove('recipientBinding');
              json['identity']['deviceId'] = 'another-device';
            },
          );
          expect(alice.transferSnapshotFor(id)?.phase, TransferPhase.failed);
          expect(alice.messageForAttachment(id)?.state, DeliveryState.failed);
          expect(
            vault._snapshot.transferSessions.single.state,
            TransferState.failed,
          );
          expect(alice.attachmentAvailableLocally(id), isFalse);
          expect(await source.readAsBytes(), [1, 2, 3, 4]);
          alice.retryAttachment(id);
          await alice.flushPendingChanges();
          expect(alice.outboundQueuePositionFor(id), 0);
          expect(adapter.entered.isCompleted, isFalse);
          expect(alice.transferSnapshotFor(id)?.phase, TransferPhase.failed);
        },
      );
    }

    test('verified pairing id changes in the copy worker', () async {
      final entered = ReceivePort();
      addTearDown(entered.close);
      final sending = alice.sendAttachmentSource(
        contact: peer,
        source: _HeldDirectSource(entered.sendPort),
        cleanMetadata: false,
      );
      final release =
          await entered.first.timeout(const Duration(seconds: 10)) as SendPort;
      try {
        expect(
          vault._snapshot.transferSessions.single.state,
          TransferState.preparing,
        );
        await acceptNewRequest();
      } finally {
        release.send(true);
        await sending;
      }
      expect(vault._snapshot.transferSessions, hasLength(1));
      adapter.release.complete();
      await _waitForIroh(() => adapter.offers == 1);
      expect(
        alice.messagesFor(peer.deviceId).where(_liveDirectAttachment),
        hasLength(1),
      );
    });

    for (final resume in [false, true]) {
      test(
        'verified pairing id changes with a queued file (restart $resume)',
        () async {
          expect(peer.canComposeOutbound, isTrue);
          expect(peer.canSendOutbound, isFalse);
          final id = await prepare();
          if (resume) await restart();
          expect(alice.outboundQueuePositionFor(id), 1);
          expect(adapter.entered.isCompleted, isFalse);
          await acceptNewRequest();
          adapter.release.complete();
          await _waitForIroh(() => adapter.offers == 1);
          expect(alice.outboundQueuePositionFor(id), 0);
          expect(
            alice.messageForAttachment(id)?.state,
            isNot(DeliveryState.canceled),
          );
        },
      );
    }

    for (final action in [
      'replace',
      'replace and restart',
      'replace, interrupt cleanup and restart',
      'rename and restart',
      'absent legacy binding and restart',
      'malformed binding and restart',
    ]) {
      test('$action after encryption but before handoff', () async {
        await alice.acceptContactPairingForTesting(peer.deviceId);
        peer = alice.contacts.single;
        final id = await prepare();
        await adapter.entered.future.timeout(const Duration(seconds: 5));
        expect(adapter.offers, 0);
        final original = adapter;
        final replaced = action.startsWith('replace');
        final interrupted = action.contains('interrupt cleanup');
        final malformed = action.startsWith('malformed');
        final legacy = action.startsWith('absent');
        if (replaced) {
          await alice.setContactSigningKeyForTesting(
            peer.deviceId,
            base64Encode(List<int>.filled(32, 7)),
          );
        }
        await alice.updateContactProfile(
          deviceId: peer.deviceId,
          alias: 'B',
          bio: '',
        );
        final session = vault._snapshot.transferSessions.single;
        expect(session.id, id);
        expect(session.sourceKind, TransferSourceKind.privateSpool);
        final spool = File(p.join(root.path, session.relativePath));
        expect(await spool.exists(), isTrue);
        expect(alice.attachmentAvailableLocally(id), isTrue);
        if (legacy || malformed || interrupted) {
          await restart(
            edit: (row, json) {
              if (legacy) {
                row.remove('recipientBinding');
              } else if (interrupted) {
                // The cancellation is already durable when the process
                // stops between closing the source and removing the spool.
                row['state'] = TransferState.canceled.name;
                final parent = (json['conversations'] as List)
                    .expand((chat) => chat['messages'] as List)
                    .singleWhere(
                      (message) => message['id'] == session.messageId,
                    );
                parent['state'] = DeliveryState.canceled.name;
              } else {
                // Explicit null must not be interpreted as a legacy transfer.
                row['recipientBinding'] = null;
              }
            },
          );
          if (legacy) {
            await alice.flushPendingChanges();
            expect(
              vault._snapshot.transferSessions.single.recipientBinding,
              session.recipientBinding,
            );
          }
        } else if (action.endsWith('restart')) {
          await restart();
        }
        adapter.release.complete();
        if (!replaced && !malformed) {
          await _waitForIroh(() => adapter.offers == 1);
          expect(await spool.exists(), isTrue);
          expect(alice.attachmentAvailableLocally(id), isTrue);
          expect(
            alice.messageForAttachment(id)?.state,
            isNot(DeliveryState.canceled),
          );
        } else {
          await _waitForIroh(
            () =>
                adapter.offers > 0 ||
                !vault._snapshot.transferSessions.any(
                  (s) => s.id == id && s.state != TransferState.canceled,
                ),
          );
          expect(adapter.offers, 0);
          expect(alice.outboundQueuePositionFor(id), 0);
          expect(alice.outboundAttachmentProgress(id), isNull);
          expect(
            alice.messagesFor(peer.deviceId).where(_liveDirectAttachment),
            isEmpty,
          );
          await _waitForIroh(
            () => !alice.attachmentAvailableLocally(id) && !spool.existsSync(),
            timeout: const Duration(seconds: 3),
            reason: 'Retired transfer still exposes its private spool.',
          );
        }
        expect(original.offers, 0);
      });
    }
  });

  group('Direct attachment lifetime', () {
    late MessengerController alice;
    late _DirectLifetimeVault vault;
    late _FakeRelayClient relay;
    late ContactRecord peer;
    late Directory root;
    late bool notified;
    Future<void> Function()? beforeCopy;
    late bool allowSpool;

    setUp(() async {
      vault = _DirectLifetimeVault();
      relay = _FakeRelayClient();
      root = _tempDirRemovedAfterTest('conest-direct-retired-');
      beforeCopy = null;
      notified = false;
      allowSpool = true;
      alice = await _createController(
        relayClient: relay,
        displayName: 'Alice',
        vaultStore: vault,
        attachmentRootProvider: () async => root,
        storageCapacityProvider: (_) async {
          final gate = beforeCopy;
          beforeCopy = null;
          if (gate != null) await gate();
          return StorageCapacity(
            freeBytes: allowSpool ? 1 << 33 : 0,
            totalBytes: 1 << 34,
          );
        },
      );
      addTearDown(alice.dispose);
      final payload = _bobInvite().encodePayload();
      await alice.addContactFromInvite(
        alias: 'Bob',
        payload: payload,
        codephrase: currentPairingCodeSnapshotForPayload(payload).codephrase,
      );
      await alice.acceptContactPairingForTesting(
        alice.contacts.single.deviceId,
      );
      peer = alice.contacts.single;
      expect(peer.canSendOutbound, isTrue);
      await alice.flushPendingChanges();
      void observe() {
        if (vault.retired &&
            alice.messagesFor(peer.deviceId).any(_liveDirectAttachment)) {
          notified = true;
        }
      }

      alice.addListener(observe);
      alice.transferProgressListenable.addListener(observe);
    });

    Future<Object?> send({
      StagedAttachment? source,
      bool allowOriginalFallback = false,
    }) async {
      try {
        await alice.sendAttachmentSource(
          contact: peer,
          source:
              source ??
              StagedAttachment(
                id: 'direct',
                fileName: 'direct.bin',
                mimeType: 'application/octet-stream',
                sizeBytes: 4,
                bytes: Uint8List.fromList([1, 2, 3, 4]),
              ),
          cleanMetadata: false,
          allowOriginalFallback: allowOriginalFallback,
        );
        return null;
      } catch (error) {
        return error;
      }
    }

    Future<void> check(Future<Object?> operation) async {
      // Retired targets may be silently dropped or report a stale operation.
      // In particular a failed copy must not offer to send the original.
      expect(await operation, anyOf(isNull, isA<StateError>()));
      await alice.flushPendingChanges();
      expect(vault.published, isFalse);
      expect(notified, isFalse);
      expect(
        alice.messagesFor(peer.deviceId).where(_liveDirectAttachment),
        isEmpty,
      );
      expect(
        vault._snapshot.conversations
            .expand((chat) => chat.messages)
            .where(_liveDirectAttachment),
        isEmpty,
      );
      expect(
        vault._snapshot.transferSessions.where(
          (session) => session.state != TransferState.canceled,
        ),
        isEmpty,
      );
      expect(
        relay.storedEnvelopes.where((e) => e.kind == 'attachment_offer'),
        isEmpty,
      );
      expect(relay.blobs, isEmpty);
      for (final name in ['spool', 'cache']) {
        final directory = Directory(p.join(root.path, name));
        if (await directory.exists()) {
          expect(
            await directory.list().where((e) => e is File).toList(),
            isEmpty,
          );
        }
      }
    }

    test('contact removed before the provisional row', () async {
      final sending = send();
      // Key extraction suspends before the first message is inserted.
      vault.retired = true;
      await alice.removeContact(peer.deviceId, notifyPeer: false);
      await check(sending);
    });

    for (final action in ['remove', 'reset', 'reset Saved']) {
      test('$action while waiting for spool capacity', () async {
        if (action == 'reset Saved') peer = alice.savedMessagesContact!;
        final entered = Completer<void>();
        final release = Completer<void>();
        beforeCopy = () {
          entered.complete();
          return release.future;
        };
        final sending = send();
        try {
          await entered.future.timeout(const Duration(seconds: 10));
          if (action == 'remove') {
            await alice.removeContact(peer.deviceId, notifyPeer: false);
          } else {
            final original = alice.identity!.deviceId;
            await alice.resetIdentity();
            await alice.createIdentity(displayName: 'New profile');
            expect(alice.identity!.deviceId, isNot(original));
          }
          vault.retired = true;
        } finally {
          release.complete();
        }
        await check(sending);
      });
    }

    test('an original-file retry cannot follow a changed recipient', () async {
      final selected = _tempDirRemovedAfterTest('conest-direct-original-');
      final original = File(p.join(selected.path, 'original.bin'));
      await original.writeAsBytes([1, 2, 3, 4], flush: true);
      final source = StagedAttachment(
        id: 'original',
        fileName: 'original.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: 4,
        filePath: original.path,
      );
      allowSpool = false;
      expect(await send(source: source), isA<AttachmentSpoolException>());
      final entered = Completer<void>();
      final release = Completer<void>();
      beforeCopy = () {
        entered.complete();
        return release.future;
      };
      final sending = send(source: source, allowOriginalFallback: true);
      try {
        await entered.future.timeout(const Duration(seconds: 10));
        await alice.setContactSigningKeyForTesting(
          peer.deviceId,
          base64Encode(List<int>.filled(32, 7)),
        );
        vault.retired = true;
      } finally {
        release.complete();
      }
      await check(sending);
      expect(await original.readAsBytes(), [1, 2, 3, 4]);
    });

    for (final action in ['cancel', 'change key', 'change key and fail']) {
      test('$action in the copy worker', () async {
        final entered = ReceivePort();
        addTearDown(entered.close);
        final sending = send(source: _HeldDirectSource(entered.sendPort));
        final release =
            await entered.first.timeout(const Duration(seconds: 10))
                as SendPort;
        try {
          final session = vault._snapshot.transferSessions.single;
          expect(session.state, TransferState.preparing);
          if (action == 'cancel') {
            await alice.cancelTransfer(session.id);
            expect(
              vault._snapshot.transferSessions.single.state,
              TransferState.canceled,
            );
          } else {
            final changed = base64Encode(List<int>.filled(32, 7));
            await alice.setContactSigningKeyForTesting(peer.deviceId, changed);
            expect(alice.contacts.single.signingPublicKeyBase64, changed);
            expect(peer.signingPublicKeyBase64, isNot(changed));
          }
          vault.retired = true;
        } finally {
          release.send(action != 'change key and fail');
        }
        await check(sending);
      });
    }
  });
}

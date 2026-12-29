part of 'messenger_controller_test.dart';

// Opt in with --dart-define=M33_ACCEPTANCE=true. Each scenario streams
// 100 MB through the in-process transport and reopens an encrypted vault.
void _registerTransferIntegrity(
  Future<void> Function(
    MessengerController,
    MessengerController,
    List<MessengerController>,
  )
  link,
) {
  for (final scenario in ['automatic', 'manual', 'cache']) {
    test(
      'M33 transfer integrity $scenario',
      () async {
        final cache = scenario == 'cache';
        final manual = scenario == 'manual';
        final root = await Directory.systemTemp.createTemp('linked-transfer-');
        final network = _InProcessIrohNetwork();
        final relay = _FakeRelayClient();
        VaultStore open() => VaultStore(
          vaultFileProvider: () async => File(p.join(root.path, 'vault')),
          keyProvider: FileVaultKeyProvider(
            fileProvider: () async => File(p.join(root.path, 'key')),
          ),
        );
        var disk = open();
        var running = false;
        late MessengerController alice;
        Future<void> start({bool fresh = false}) async {
          alice = await _createController(
            displayName: 'Alice',
            relayClient: relay,
            vaultStore: disk,
            createIdentity: fresh,
            transportRegistryFactory: network.registry,
            attachmentRootProvider: () async =>
                Directory(p.join(root.path, 'attachments')),
          );
          running = true;
        }

        Future<void> stop() async {
          await alice.flushPendingChanges();
          alice.dispose();
          running = false;
          await alice.flushPendingChanges();
          await disk.closeGroupHistory();
        }

        addTearDown(() async {
          if (running) {
            await stop();
          } else {
            await disk.closeGroupHistory();
          }
          for (var n = 0; await root.exists(); n++) {
            try {
              await root.delete(recursive: true);
            } on FileSystemException {
              if (n > 20) {
                rethrow;
              }
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
        });
        Future<MessengerController> make(String name) async {
          final c = await _createController(
            displayName: name,
            relayClient: relay,
            transportRegistryFactory: network.registry,
          );
          addTearDown(c.dispose);
          return c;
        }

        await start(fresh: true);
        final bob = await make('Bob');
        final phone = await make('Phone');
        await _pairControllers(alice, bob);
        await link(alice, phone, [bob]);
        final tablet = await make('Tablet');
        await link(alice, tablet, [phone, bob]);
        final alternate = tablet.identity!.deviceId;
        await tablet.updateGlobalConnectivity(
          tablet.identity!.connectivity.copyWith(
            autoDownloadPreset: AutoDownloadPreset.custom,
          ),
        );
        final device = phone.identity!.deviceId;
        final peer = bob.identity!.deviceId;
        final self = alice.identity!.deviceId;
        void poll() {
          for (final c in [alice, phone, bob, tablet]) {
            unawaited(c.pollNow());
          }
        }

        await _waitForIroh(() {
          poll();
          return phone.ownDevices.length == 2 &&
              tablet.ownDevices.length == 2 &&
              alice.ownDevices.any((d) => d.deviceId == device) &&
              bob.linkedDevicesOf(self).isNotEmpty;
        }, reason: 'link did not settle');
        for (final side in [phone, alice, tablet]) {
          await side.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
          expect(side.ownDeviceSyncPolicy.fastConfirmed, isTrue);
        }
        final secondary = BlockSource.peer(alternate);
        final route = (
          phone.identity!.irohEndpointId!,
          alice.identity!.irohEndpointId!,
        );
        final secondRoute = (tablet.identity!.irohEndpointId!, route.$2);
        final before = <int>[];
        final after = <int>{};
        var reopened = false;
        if (cache) {
          // Keep the tablet waiting while Alice obtains the whole file.
          final target = tablet.identity!.irohEndpointId!;
          final origin = phone.identity!.irohEndpointId!;
          final holder = alice.identity!.irohEndpointId!;
          final blockedRanges = [(origin, target), (holder, target)];
          network.onAttachmentRangeAttempt = (_, _) {
            network.droppedPairs.addAll(blockedRanges);
          };
          network.onAttachmentRange = (_, _, _) async {
            network.droppedPairs.removeAll(blockedRanges);
          };
        } else {
          // Allow only the first range to arrive before shutting down the receiver.
          network.onAttachmentRangeAttempt = (range, _) {
            if (!reopened) {
              if (range.offset != 0 || before.isNotEmpty) {
                network.droppedPairs.add(route);
              }
              network.droppedPairs.add(secondRoute);
            }
          };
          network.onAttachmentRange = (path, range, dropped) async {
            network.droppedPairs.remove(route);
            network.droppedPairs.remove(secondRoute);
            if (dropped) return;
            if (!reopened && path == route) {
              before.add(range.offset);
            }
            if (reopened && path == secondRoute) {
              after.add(range.offset);
            }
          };
        }
        const length = 100000000;
        int sample(int i) => ((i * 131) ^ (i >> 7) ^ (i >> 19)) & 255;
        Future<void> send() async {
          final input = File(p.join(root.path, 'restart.bin'));
          final out = await input.open(mode: FileMode.write);
          try {
            final data = Uint8List(256 * 1024);
            for (var offset = 0; offset < length; offset += data.length) {
              final count = min(data.length, length - offset);
              for (var i = 0; i < count; i++) {
                data[i] = sample(offset + i);
              }
              await out.writeFrom(data, 0, count);
            }
          } finally {
            await out.close();
          }
          expect(await input.length(), length);
          await phone.sendAttachmentSource(
            contact: phone.contacts.single,
            source: StagedAttachment(
              id: 'restart',
              fileName: 'restart.bin',
              mimeType: 'application/octet-stream',
              sizeBytes: length,
              filePath: input.path,
            ),
          );
        }

        await send();

        String? found;
        await _waitForIroh(
          () {
            poll();
            found = alice
                .messagesFor(peer)
                .where((m) => m.attachment?.fileName == 'restart.bin')
                .firstOrNull
                ?.attachment
                ?.id;
            return found != null &&
                alice.attachmentTransferProgress(found!) != null;
          },
          timeout: const Duration(seconds: 30),
          reason: 'linked attachment did not arrive',
        );
        final id = found!;
        if (alice.attachmentAwaitingAcceptance(id)) {
          await alice.acceptIncomingAttachment(id);
        }
        Future<File> verifiedFile() async {
          final file = File((await alice.attachmentCachePathFor(id))!);
          var pos = 0;
          await for (final block in file.openRead()) {
            for (final byte in block) {
              if (byte != sample(pos)) {
                fail('unexpected byte at $pos');
              }
              pos++;
            }
          }
          expect(pos, length);
          return file;
        }

        if (cache) {
          final target = tablet.identity!.irohEndpointId!;
          final origin = route.$1;
          final holder = route.$2;
          await _waitForIroh(
            () {
              poll();
              return tablet.blockSourcesForTesting(id) != null;
            },
            reason: 'no pending tablet offer',
            timeout: const Duration(seconds: 30),
          );
          final sources = tablet.blockSourcesForTesting(id)!;
          final source = BlockSource.peer(self);
          expect(sources.contains(BlockSource.peer(device)), isTrue);
          await _waitForIroh(
            () {
              poll();
              return alice.attachmentAvailableLocally(id) &&
                  sources.contains(source);
            },
            reason: 'tablet never learned the first completed copy',
            timeout: const Duration(seconds: 60),
          );
          expect(tablet.attachmentAvailableLocally(id), isFalse);
          network.blockedPairs.addAll([
            (origin, target),
            (target, origin),
            (origin, holder),
            (holder, origin),
          ]);
          relay.shouldFailStore = (_, _, _, to, envelope) =>
              to == device || envelope.senderDeviceId == device;
          final file = await verifiedFile();
          await stop();
          disk = open();
          expect(
            (await disk.load()).transferSessions.where((s) => s.id == id),
            isEmpty,
          );
          await disk.closeGroupHistory();
          disk = open();
          await start();
          expect(alice.attachmentAvailableLocally(id), isTrue);
          expect(await alice.attachmentCachePathFor(id), file.path);

          expect(
            p.isWithin(p.join(root.path, 'attachments', 'cache'), file.path),
            isTrue,
          );
          Future<(bool, bool, bool)> inspect(String label, int? size) async {
            expect(alice.identity!.deviceId, self);
            expect(
              identical(sources, tablet.blockSourcesForTesting(id)),
              isTrue,
            );
            expect(tablet.attachmentAvailableLocally(id), isFalse);
            final actual = await file.exists() ? await file.length() : null;
            expect(actual, size);

            var requests = 0;
            var replies = 0;
            alice.afterOwnSyncDecryptionForTesting = (type) async {
              if (type == 'have_q') {
                requests++;
              }
            };
            tablet.afterOwnSyncDecryptionForTesting = (type) async {
              if (type == 'have') {
                replies++;
              }
            };
            tablet.askForOtherSourcesForTesting(id, forgetDevice: self);
            expect(sources.contains(source), isFalse);
            await _waitForIroh(
              () {
                poll();
                return requests > 0;
              },
              timeout: const Duration(seconds: 10),
              reason: 'query not received for $label',
            );
            final window = Stopwatch()..start();
            while (window.elapsed < const Duration(seconds: 3)) {
              poll();
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
            final learned = sources.contains(source);
            final usable = await alice.ownDeviceServesForTesting(alternate, id);

            expect(
              identical(sources, tablet.blockSourcesForTesting(id)),
              isTrue,
            );
            expect(requests, 1);
            expect(replies, learned ? 1 : 0);
            expect(usable, label == 'intact');
            expect(tablet.attachmentAvailableLocally(id), isFalse);
            return (
              learned,
              alice.attachmentAvailableLocally(id),
              await alice.attachmentCachePathFor(id) != null,
            );
          }

          expect(await inspect('intact', length), (true, true, true));
          await stop();
          final handle = await file.open(mode: FileMode.append);
          try {
            await handle.truncate(length - 1);
          } finally {
            await handle.close();
          }
          disk = open();
          await start();
          final shortAdvertised = await inspect('short', length - 1);
          await stop();
          if (await file.exists()) {
            await file.delete();
          }
          disk = open();
          await start();
          expect(await inspect('missing', null), (false, false, false));
          expect(
            shortAdvertised,
            (false, false, false),
            reason: 'truncated cache still discoverable or marked available',
          );
          return;
        }
        final descriptor = alice.messageForAttachment(id)!.attachment!;
        final chunk = descriptor.chunkSize;

        await _waitForIroh(
          () {
            poll();
            return alice.attachmentTransferProgress(id) == chunk / length;
          },
          timeout: const Duration(seconds: 30),
          reason: 'no sequential first block',
        );
        expect(before, [0]);
        if (manual) {
          await alice.pauseAttachment(id);
        }
        await _waitForIroh(
          () {
            poll();
            return tablet.blockSourcesForTesting(id) != null;
          },
          reason: 'tablet did not receive offer',
          timeout: const Duration(seconds: 20),
        );
        if (tablet.attachmentAwaitingAcceptance(id)) {
          await tablet.acceptIncomingAttachment(id);
        }
        await _waitForIroh(
          () {
            poll();
            return tablet.attachmentAvailableLocally(id) &&
                alice.blockSourcesForTesting(id)!.contains(secondary);
          },
          timeout: const Duration(seconds: 45),
          reason: 'alternate holder did not become available',
        );
        expect(tablet.ownDeviceSyncPolicy.fastConfirmed, isTrue);
        await Future<void>.delayed(const Duration(seconds: 3));
        final progress = alice.attachmentTransferProgress(id)!;
        expect(progress, allOf(greaterThan(0), lessThan(1)));
        expect(alice.attachmentAvailableLocally(id), isFalse);
        expect(await alice.attachmentCachePathFor(id), isNull);
        await stop();
        disk = open();
        final saved = (await disk.load()).transferSessions.singleWhere(
          (s) => s.id == id,
        );
        final offsets = saved.completedChunks.map((i) => i * chunk).toSet();
        expect(offsets, isNotEmpty);
        expect(saved.completedChunks, [0]);
        expect(saved.chatDeviceId, peer);
        expect(saved.pausedByMe, manual);
        expect(
          saved.bytesTransferred,
          offsets.fold<int>(0, (n, o) => n + min(chunk, length - o)),
        );
        expect(progress, saved.bytesTransferred / length);
        final partial = File(
          p.join(root.path, 'attachments', saved.relativePath),
        );
        expect(await partial.length(), length);

        await disk.closeGroupHistory();
        disk = open();
        reopened = true;
        network.blockedPairs.addAll([route, (route.$2, route.$1)]);
        relay.shouldFailStore = (_, _, _, to, envelope) =>
            (to == device && envelope.senderDeviceId == self) ||
            (to == self && envelope.senderDeviceId == device);
        var queries = 0;
        tablet.afterOwnSyncDecryptionForTesting = (type) async {
          if (type == 'have_q') {
            queries++;
          }
        };
        await start();
        expect(alice.identity!.deviceId, self);
        expect(alice.identity!.irohEndpointId, route.$2);
        expect(alice.attachmentAvailableLocally(id), isFalse);
        expect(alice.attachmentTransferProgress(id), progress);
        expect(alice.pauseStateFor(id)?.pausedByMe, manual);
        final sources = alice.blockSourcesForTesting(id)!;
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isFalse);
        await alice.setOwnDeviceSyncSpeed(SyncSpeed.fast, confirmFast: true);
        expect(alice.ownDeviceSyncPolicy.fastConfirmed, isTrue);
        if (manual) {
          await alice.resumeAttachment(id);
        }
        final watch = Stopwatch()..start();
        var retried = false;
        while (!sources.contains(secondary) &&
            watch.elapsed < const Duration(seconds: 40)) {
          if (manual &&
              !retried &&
              watch.elapsed >= const Duration(seconds: 10)) {
            expect(alice.attachmentTransferProgress(id), progress);
            expect(alice.pauseStateFor(id)?.pausedByMe, isFalse);

            retried = true;
            alice.retryAttachment(id);
          }
          poll();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          sources.contains(secondary),
          isTrue,
          reason:
              'resume did not rediscover the available holder after $queries queries',
        );
        var last = progress;
        await _waitForIroh(
          () {
            poll();
            final value = alice.attachmentTransferProgress(id);
            if (value != null) {
              expect(value, inInclusiveRange(last, 1.0));
              last = value;
            }
            return alice.attachmentAvailableLocally(id);
          },
          timeout: const Duration(seconds: 60),
          reason: 'transfer did not finish',
        );
        expect(
          sources.deliveredBy(secondary),
          descriptor.effectiveChunkCount - 1,
        );
        expect(after, contains(chunk));
        expect(offsets.intersection(after), isEmpty);
        expect(offsets.union(after), hasLength(descriptor.effectiveChunkCount));
        expect(alice.attachmentTransferProgress(id), isNull);
        final file = await verifiedFile();
        expect(await partial.exists(), isFalse);
        await stop();
        disk = open();
        expect(
          (await disk.load()).transferSessions.where((s) => s.id == id),
          isEmpty,
        );
        await disk.closeGroupHistory();
        disk = open();
        await start();
        expect(alice.attachmentAvailableLocally(id), isTrue);
        expect(await alice.attachmentCachePathFor(id), file.path);
      },
      timeout: const Timeout(Duration(minutes: 4)),
      skip: const bool.fromEnvironment('M33_ACCEPTANCE')
          ? false
          : 'Opt-in 100 MB transfer',
    );
  }
}

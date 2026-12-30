part of 'messenger_controller_test.dart';

class _TrialVault extends _MemoryVaultStore {
  _TrialVault(this.enabled);
  final bool enabled;

  @override
  bool get enableProviderReservationTrial => enabled;
}

Future<VaultStore> _retainedTrialVault(String prefix, bool enabled) async {
  final root = _tempDirRemovedAfterTest(prefix);
  final vault = VaultStore(
    enableProviderReservationTrial: enabled,
    vaultFileProvider: () async => File('${root.path}/vault'),
    keyProvider: FileVaultKeyProvider(
      fileProvider: () async => File('${root.path}/key'),
    ),
  );
  // Disposal may enqueue another lifecycle write after the explicit flush.
  // Use the application's own close barrier before removing the directory.
  final owner = AppInstanceLock(directory: root, vaultStore: vault);
  expect(await owner.acquire(), isTrue);
  addTearDown(owner.release);
  addTearDown(vault.closeGroupHistory);
  return vault;
}

void _disposeAfterTrialSaves(MessengerController controller) {
  addTearDown(() async {
    try {
      // The temporary key and journal must outlive the final asynchronous
      // write after a profile is reopened or a file is paused.
      await controller.flushPendingChanges();
    } finally {
      controller.dispose();
    }
  });
}

class _ReviewStorage {
  final _asked = Completer<void>();
  final _answer = Completer<void>();
  bool _hold = false;

  Future<StorageCapacity> read(String _) async {
    if (_hold) {
      _hold = false;
      _asked.complete();
      await _answer.future;
    }
    return const StorageCapacity(freeBytes: 1 << 30, totalBytes: 2 << 30);
  }

  Future<void> dismiss(
    MessengerController receiver,
    String id,
    Future<bool> Function() submit,
    FutureOr<void> Function() cancel,
  ) async {
    _hold = true;
    final pending = submit();
    try {
      await _asked.future.timeout(const Duration(seconds: 5));
      expect(receiver.attachmentAcceptanceInProgress(id), isTrue);
      await cancel();
    } finally {
      _answer.complete();
    }
    expect(await pending, isFalse);
    await _waitForIroh(() => !receiver.attachmentAcceptanceInProgress(id));
    expect(receiver.attachmentAwaitingAcceptance(id), isTrue);
    expect(receiver.attachmentAvailableLocally(id), isFalse);
    expect(receiver.canDownloadIgnoringStorageReserve(id), isFalse);
  }
}

abstract class _CopyPair {
  StorageCapacityProvider? receiverStorage;
  final relay = _FakeRelayClient();
  late MessengerController sender;
  late MessengerController receiver;
  late VaultStore vault;
  late Uint8List bytes;
  late String id;
  int requests = 0;
  Duration elapsed = Duration.zero;
  DateTime get now => DateTime.now().toUtc().add(elapsed);
  String get deliveryDiagnostics => '';

  ChatMessage get row => sender
      .messagesFor(receiver.identity!.deviceId)
      .singleWhere((message) => message.attachment?.id == id);

  Future<void> waitForDelivery() async {
    const deadline = Duration(seconds: 5);
    final elapsed = Stopwatch()..start();
    // The fake mailbox has no long poll. Drain on arrival, allowing the
    // verification checkpoint and receipt to finish between batches.
    var pending = true;
    var changed = Completer<void>();
    void wake() {
      if (!changed.isCompleted) changed.complete();
    }

    relay.onEnqueued = () {
      pending = true;
      wake();
    };
    sender.addListener(wake);
    sender.conversationRevision.addListener(wake);
    try {
      while (true) {
        if (pending && elapsed.elapsed < deadline) {
          pending = false;
          await Future.wait([sender.pollNow(), receiver.pollNow()]);
        }
        if (row.state == DeliveryState.delivered ||
            row.state == DeliveryState.read) {
          expect(receiver.attachmentBytesFor(id), bytes);
          return;
        }
        final remaining = deadline - elapsed.elapsed;
        if (remaining <= Duration.zero) break;
        await changed.future.timeout(remaining, onTimeout: () {});
        changed = Completer<void>();
        // A mailbox can update the row before its batched notification.
        // Observe the state once at the deadline without polling again.
      }
    } finally {
      sender.conversationRevision.removeListener(wake);
      sender.removeListener(wake);
      relay.onEnqueued = null;
    }
    fail(
      'No verified file completion. Sender ${row.state}, '
      'receiver local ${receiver.attachmentAvailableLocally(id)}, '
      'peer requests $requests, '
      'stored ${relay.storedEnvelopes.map((e) => e.kind).toSet()}'
      '$deliveryDiagnostics',
    );
  }
}

/// Two real controllers and a file-backed sender vault. Only the server
/// sockets and the XMPP service's private HTTPS storage are faked.
class _XmppCopyPair extends _CopyPair {
  final network = FakeXmppServer()
    ..addAccount('sender', 'synthetic')
    ..addAccount('receiver', 'synthetic')
    ..addAccount('other', 'synthetic');
  final http = FakeXmppUpload();
  Future<void> start({
    int size = 71023,
    int? limit = 131088,
    bool enabled = true,
    bool receiverEnabled = true,
    bool differentLogin = false,
    EnergyPolicy? senderEnergy,
    EnergyPolicy? receiverEnergy,
  }) async {
    final old = MessengerController.blobLeaveDelay;
    MessengerController.blobLeaveDelay = const Duration(minutes: 2);
    addTearDown(() => MessengerController.blobLeaveDelay = old);
    network.providerUploadLimit = limit;
    vault = await _retainedTrialVault('conest-xmpp-copy-', enabled);
    Future<MessengerController> open(String name, VaultStore store) async {
      final controller = await _createController(
        relayClient: relay,
        vaultStore: store,
        displayName: name,
        storageCapacityProvider: identical(store, vault)
            ? null
            : receiverStorage,
        nowProvider: () => now,
        lanAddresses: const [],
        energyPolicy:
            (identical(store, vault) ? senderEnergy : receiverEnergy) ??
            EnergyPolicy.fixed(EnergyMode.unconstrained),
        xmppNetwork: XmppNetwork(
          connector: network.connect,
          webSocketConnector: network.connectWebSocket,
          webSocketLookup: null,
        ),
      );
      _disposeAfterTrialSaves(controller);
      return controller;
    }

    sender = await open('Sender', vault);
    receiver = await open('Receiver', _TrialVault(receiverEnabled));
    await _pairControllers(sender, receiver);
    await receiver.updateGlobalConnectivity(
      receiver.identity!.connectivity.copyWith(
        autoDownloadPreset: AutoDownloadPreset.custom,
      ),
    );
    for (final device in [sender, receiver]) {
      final name = device == sender ? 'sender' : 'receiver';
      await device.enableXmppCarrier(
        jid: '$name@xmpp.test',
        password: 'synthetic',
      );
      if (device == sender && differentLogin) {
        await device.enableXmppChats(
          jid: 'other@xmpp.test',
          password: 'synthetic',
        );
      } else {
        await device.enableXmppChats();
      }
      await _waitForIroh(
        () =>
            device.xmppChannel?.state == XmppCarrierState.connected &&
            device.xmppChatClient?.canSendFiles == true,
      );
      await device.flushPendingChanges();
    }
    relay.shouldFailStore = (_, _, _, _, envelope) {
      if (envelope.kind == 'attachment_chunk_request') {
        requests++;
        return true;
      }
      return envelope.kind == 'attachment_chunk';
    };
    bytes = Uint8List(size)..last = 29;
    await sender.sendAttachment(
      contact: sender.contacts.single,
      bytes: bytes,
      fileName: 'report.bin',
    );
    id = sender
        .messagesFor(receiver.identity!.deviceId)
        .singleWhere((message) => message.hasAttachment)
        .attachment!
        .id;
    await _waitForIroh(() {
      unawaited(receiver.pollNow());
      return receiver.attachmentAwaitingAcceptance(id) &&
          (row.state == DeliveryState.relayed ||
              row.state == DeliveryState.local);
    });
  }

  Future<bool> upload() async {
    final action = sender.reviewXmppCopy(id);
    expect(action, isNotNull);
    expect(action!.outbound, isTrue);
    expect(action.account, 'sender@xmpp.test');
    expect(action.service, network.uploadDomain);
    return http.run(action.confirm);
  }

  Future<void> startCopy(bool packed, {bool receiverEnabled = true}) => packed
      ? start(
          size: 131073,
          limit: 131073 + 32,
          receiverEnabled: receiverEnabled,
        )
      : start(receiverEnabled: receiverEnabled);

  Future<void> arrive() async {
    await _waitForIroh(() {
      unawaited(receiver.pollNow());
      return receiver.canReviewXmppCopy(id);
    }, reason: 'Missing authenticated XMPP copy notice');
  }

  Future<bool> download() => http.run(receiver.reviewXmppCopy(id)!.confirm);
}

class _PersonalMailPair extends _CopyPair {
  static const from = 'sender@personal.test';
  static const to = 'receiver@personal.test';
  late FakeMailServer server;
  List<FakeMail> get copies =>
      server.mailboxes[to]!.where((mail) => mail.isPersonalCopy).toList();

  @override
  String get deliveryDiagnostics =>
      ', sender pause ${sender.pauseStateFor(id)}, '
      'receiver pause ${receiver.pauseStateFor(id)}, '
      'polls ${relay.fetchAttempts.length}, '
      'waiting ${relay._queues[sender.identity!.deviceId]?.map((e) => e.kind).toList()}, '
      'mailbox ${receiver.emailChannel?.state}, '
      'read-only selections ${server.readOnlySelections}, '
      'searches ${server.objectSearches}, headers ${server.headersPeeked}, '
      'objects ${copies.map((mail) => mail.uid).toList()}, '
      'bodies ${server.fetched}';

  Future<void> start({
    int size = 71023,
    bool senderEnabled = true,
    bool receiverEnabled = true,
    String? chatmail,
    EnergyPolicy? senderEnergy,
    EnergyPolicy? receiverEnergy,
  }) async {
    final old = MessengerController.blobLeaveDelay;
    MessengerController.blobLeaveDelay = const Duration(minutes: 2);
    addTearDown(() => MessengerController.blobLeaveDelay = old);
    server = await FakeMailServer.start(
      requireEncryption: false,
      preprovisionedOnly: true,
    );
    server.passwords.addAll({from: 'synthetic', to: 'synthetic'});
    addTearDown(server.close);
    vault = await _retainedTrialVault('conest-mail-copy-', senderEnabled);
    Future<MessengerController> open(String name, VaultStore store) async {
      final controller = await _createController(
        relayClient: relay,
        vaultStore: store,
        displayName: name,
        storageCapacityProvider: identical(store, vault)
            ? null
            : receiverStorage,
        nowProvider: () => now,
        lanAddresses: const [],
        mailConnector: server.connect,
        energyPolicy:
            (identical(store, vault) ? senderEnergy : receiverEnergy) ??
            EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      _disposeAfterTrialSaves(controller);
      return controller;
    }

    Future<void> connect(MessengerController controller, String mail) async {
      await controller.enableOwnEmailCarrier(
        mail: mail,
        password: 'synthetic',
        imapHost: 'personal.test',
        smtpHost: 'personal.test',
        chatmail: chatmail == mail,
      );
      await _waitForIroh(
        () => controller.emailChannel?.state == EmailCarrierState.connected,
      );
      await controller.flushPendingChanges();
    }

    sender = await open('Sender', vault);
    receiver = await open('Receiver', _TrialVault(receiverEnabled));
    await _pairControllers(sender, receiver);
    // Keep approval on the original relay. Only the authenticated contacts
    // may learn the two mailbox addresses used by the optional transfer.
    await Future.wait([connect(sender, from), connect(receiver, to)]);
    await receiver.updateGlobalConnectivity(
      receiver.identity!.connectivity.copyWith(
        autoDownloadPreset: AutoDownloadPreset.custom,
      ),
    );
    await _waitForIroh(() {
      unawaited(sender.pollNow());
      unawaited(receiver.pollNow());
      return [sender, receiver].every(
        (controller) =>
            controller.contacts.single.carrierAddress(
              TransportKind.deltaChat,
            ) !=
            null,
      );
    }, reason: 'Paired mailboxes were not advertised');
    relay.shouldFailStore = (_, _, _, _, envelope) {
      if (envelope.kind == 'attachment_chunk_request') {
        requests++;
        return true;
      }
      return envelope.kind == 'attachment_chunk';
    };
    bytes = Uint8List(size)..last = 29;
    await sender.sendAttachment(
      contact: sender.contacts.single,
      bytes: bytes,
      fileName: 'private-report.bin',
    );
    id = sender
        .messagesFor(receiver.identity!.deviceId)
        .singleWhere((message) => message.hasAttachment)
        .attachment!
        .id;
    await _waitForIroh(() {
      unawaited(receiver.pollNow());
      return receiver.attachmentAwaitingAcceptance(id) &&
          (row.state == DeliveryState.relayed ||
              row.state == DeliveryState.local);
    }, reason: 'No ordinary direct mail-copy offer');
  }

  Future<void> request() async {
    expect(receiver.emailCopyAction(id), RetainedEmailAction.request);
    final review = receiver.reviewEmailCopy(id)!;
    expect(review.account, to);
    expect(review.otherMailbox, from);
    expect(await review.confirm(), isTrue);
    await _waitForIroh(() {
      unawaited(sender.pollNow());
      return sender.emailCopyAction(id) == RetainedEmailAction.send;
    }, reason: 'No authenticated email copy request');
  }

  Future<void> send() async {
    final review = sender.reviewEmailCopy(id)!;
    expect(review.account, from);
    expect(review.otherMailbox, to);
    expect(await review.confirm(), isTrue);
    await _waitForIroh(() {
      unawaited(receiver.pollNow());
      return receiver.emailCopyAction(id) == RetainedEmailAction.download;
    }, reason: 'No signed email copy notice');
  }
}

class _StoredPieceMedia extends FakeMatrixNative {
  _StoredPieceMedia() : super(FakeMatrixHub()) {
    rooms = [
      {'roomId': room, 'name': 'Room'},
    ];
  }

  static const room = '!room:example.org';
  late Uint8List bytes;
  int downloads = 0;

  @override
  Future<Map<String, dynamic>> request(
    String op, [
    Map<String, Object?> parameters = const {},
    Duration timeout = const Duration(minutes: 2),
  ]) async {
    if (op == 'download') {
      downloads++;
      await File(parameters['path'] as String).writeAsBytes(bytes);
      return {'bytes': bytes.length};
    }
    if (op == 'send_file') throw UnsupportedError('Unexpected public message');
    return super.request(op, parameters, timeout);
  }
}

class _TrialTransfer implements ProviderAccess {
  _TrialTransfer({Uint8List? bytes})
    : bytes = bytes ?? (Uint8List(71023)..last = 29);
  final api = _StoredPieceMedia();
  final relay = _FakeRelayClient();
  final Uint8List bytes;
  late MessengerController receiver;
  late MessengerController sender;
  late ChatMessage message;
  late ProviderDescriptor offer;
  late MatrixRoomMedia media;
  int requests = 0;
  bool signed = true;
  bool consent = true;
  int admissions = 0;
  void Function()? onRead;
  String get id => message.attachment!.id;
  String get senderId => sender.identity!.deviceId;

  @override
  String get recipientId => receiver.identity!.deviceId;
  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      signed && descriptor.binding == offer.binding;
  @override
  bool allowsRetention(ProviderDescriptor descriptor) => consent;
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;

  Future<void> start({
    bool enabled = true,
    bool damage = false,
    bool outbox = false,
    bool cachedOriginal = false,
    StorageCapacityProvider? receiverStorage,
    MailConnector? trialMailbox,
    LanDirectChannel? direct,
    Future<void> Function(_TrialTransfer transfer)? issue,
  }) async {
    final prior = MessengerController.blobLeaveDelay;
    MessengerController.blobLeaveDelay = const Duration(minutes: 2);
    addTearDown(() => MessengerController.blobLeaveDelay = prior);
    receiver = await _createController(
      relayClient: relay,
      displayName: 'Receiver',
      matrixCarrierEnabled: true,
      matrixNativeApi: api,
      storageCapacityProvider: receiverStorage,
      lanAddresses: const [],
      lanDirectChannel: direct,
      vaultStore: _TrialVault(enabled),
      mailConnector: trialMailbox,
    );
    addTearDown(receiver.dispose);
    VaultStore? vault;
    FakeMailServer? server;
    if (outbox) {
      vault = await _retainedTrialVault('conest-provider-outbox-', enabled);
      if (trialMailbox == null) {
        server = await FakeMailServer.start();
        addTearDown(server.close);
      }
    }
    sender = await _createController(
      relayClient: relay,
      displayName: 'Sender',
      lanAddresses: const [],
      vaultStore: vault,
      mailConnector: trialMailbox ?? server?.connect,
    );
    if (vault == null) {
      addTearDown(sender.dispose);
    } else {
      _disposeAfterTrialSaves(sender);
      if (trialMailbox == null) {
        await sender.enableChatmailCarrier('chat.test');
      } else {
        await sender.enableOwnEmailCarrier(
          mail: 'sender@chat.test',
          password: 'synthetic',
          imapHost: 'chat.test',
          smtpHost: 'chat.test',
        );
      }
      await sender.flushPendingChanges();
      expect(await vault.initializeProviderReservations(), enabled);
    }
    await _pairControllers(sender, receiver);
    await receiver.updateGlobalConnectivity(
      receiver.identity!.connectivity.copyWith(
        autoDownloadPreset: AutoDownloadPreset.custom,
      ),
    );
    final client = receiver.matrixClient!;
    await client.signInWithPassword(
      homeserver: 'https://example.org',
      user: 'receiver',
      password: 'synthetic',
    );
    await client.refreshRooms();
    relay.shouldFailStore = (_, _, _, _, envelope) {
      if (envelope.kind == 'attachment_chunk_request') {
        requests++;
        return true;
      }
      return envelope.kind == 'attachment_chunk';
    };
    if (issue == null) {
      await sender.sendAttachment(
        contact: sender.contacts.single,
        bytes: bytes,
        fileName: 'stored-piece.bin',
      );
    } else {
      await issue(this);
    }
    await _waitForIroh(() {
      unawaited(receiver.pollNow());
      final received = receiver
          .messagesFor(senderId)
          .where(
            (m) => issue == null
                ? m.attachment?.fileName == 'stored-piece.bin'
                : m.attachment != null,
          )
          .firstOrNull;
      if (received == null) return false;
      message = received;
      return receiver.attachmentAwaitingAcceptance(received.attachment!.id);
    });
    final file = message.attachment!;
    expect(file.chunkSize, 128 * 1024);
    expect(
      file.chunkCount,
      (bytes.length + file.chunkSize - 1) ~/ file.chunkSize,
    );
    if (issue != null) return;
    if (cachedOriginal) {
      api.bytes = Uint8List.fromList(bytes);
    } else {
      final worker = AttachmentBlockWorker();
      try {
        final result = await worker.encrypt(
          key: base64Decode(file.encryptionKeyBase64),
          nonce: Uint8List(24)..setAll(0, base64Decode(file.noncePrefixBase64)),
          aad: Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'version': 2,
                'attachmentId': file.id,
                'fileHashBase64': file.fileHashBase64,
                'sizeBytes': file.sizeBytes,
                'blockSize': file.chunkSize,
                'index': 0,
                'plaintextLength': bytes.length,
              }),
            ),
          ),
          plaintext: bytes,
        );
        api.bytes = Uint8List.fromList(result.ciphertext);
      } finally {
        worker.close();
      }
    }
    if (damage) api.bytes.last ^= 1;
    offer = ProviderDescriptor(
      providerId: 'matrix',
      transferId: file.id,
      objectId: 'piece',
      recipientId: recipientId,
      length: api.bytes.length,
      digest: hashes.sha256.convert(api.bytes).toString(),
      expiresAtMs: DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch,
    );
    const room = _StoredPieceMedia.room;
    client.timeline(room).appendAll([
      {
        'type': 'm.room.message',
        'event_id': 'piece',
        'sender': '@peer:example.org',
        'origin_server_ts': 123,
        'content': {
          'msgtype': 'm.file',
          'body': 'piece.bin',
          'url': 'mxc://example.org/piece',
        },
      },
    ]);
    media = MatrixRoomMedia(client, room, client.timeline(room)['piece']!);
    // Populate the private cache explicitly, entirely within the fake SDK.
    await media.cached();
    expect(api.downloads, 1);
  }

  void Function()? stage({String? from, String? messageId}) =>
      receiver.offerRetainedProvider(
        senderDeviceId: from ?? senderId,
        messageId: messageId ?? message.id,
        descriptor: offer,
        access: this,
        source: RetainedProviderSource.matrixCache(
          media: media,
          authenticatesMedia: (view, descriptor) {
            admissions++;
            onRead?.call();
            return identical(view, media) &&
                view.item.eventId == descriptor.objectId &&
                view.item.media?['url'] == 'mxc://example.org/piece';
          },
        ),
      );
}

/// The local test account owns a single pacing turn. Only its final
/// authorize() advances issued, and only the real file receipt can close it.
class _TrialOutbox implements AccountSmtp, ProviderAccess {
  _TrialOutbox.fromOffer(this.transfer, SignedRetainedEmail offer) {
    descriptor = offer.descriptor;
    incarnation = transfer.sender.emailChannel!;
    mailbox = transfer.sender.emailCarrierConfig!.mail;
  }

  _TrialOutbox(this.transfer, {int extend = 0, String? digest}) {
    final prior = transfer.offer;
    descriptor = ProviderDescriptor(
      providerId: 'email',
      transferId: prior.transferId,
      objectId: prior.objectId,
      recipientId: prior.recipientId,
      length: prior.length,
      digest: digest ?? prior.digest,
      expiresAtMs: prior.expiresAtMs + extend,
    );
    incarnation = transfer.sender.emailChannel!;
    mailbox = transfer.sender.emailCarrierConfig!.mail;
  }

  final _TrialTransfer transfer;
  late final ProviderDescriptor descriptor;
  @override
  late Object incarnation;
  @override
  late String mailbox;
  bool signed = true;
  bool consent = true;
  bool loseReply = false;
  bool paced = false;
  int encoded = 0;
  int issued = 0;
  Uint8List? sealed;
  Uint8List? submitted;
  Completer<void>? pace;
  Completer<void>? reply;
  final waiting = Completer<void>();
  final dispatched = Completer<void>();

  @override
  String get recipientId => transfer.recipientId;
  @override
  bool authenticates(ProviderDescriptor offer) =>
      signed && descriptor.binding == offer.binding;
  @override
  bool allowsRetention(ProviderDescriptor offer) => consent;
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;
  @override
  bool permits(ProviderDescriptor offer) => descriptor.binding == offer.binding;

  @override
  Future<Uint8List> encode(Uint8List bytes, Future<void> cancelled) async {
    encoded++;
    sealed = bytes;
    return bytes;
  }

  @override
  Future<void> submit(
    Uint8List message,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    paced = TurnToken.take();
    if (!waiting.isCompleted) waiting.complete();
    if (pace case final gate?) await gate.future;
    if (!authorize()) return;
    issued++;
    submitted = message;
    if (!dispatched.isCompleted) dispatched.complete();
    if (reply case final gate?) await gate.future;
    if (loseReply) throw StateError('Lost SMTP reply');
  }

  ChatMessage get row => transfer.sender
      .messagesFor(recipientId)
      .singleWhere((message) => message.attachment?.id == transfer.id);

  // A delivery state can change before the same poll has persisted it.
  // Finish every poll before the fixture can remove its vault and key.
  Future<void> waitForDelivery(String reason, {bool pollPeer = false}) async {
    final elapsed = Stopwatch()..start();
    do {
      await Future.wait([
        transfer.sender.pollNow(),
        if (pollPeer) transfer.receiver.pollNow(),
      ]);
      if (row.state == DeliveryState.delivered ||
          row.state == DeliveryState.read) {
        await transfer.sender.flushPendingChanges();
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    } while (elapsed.elapsed < const Duration(seconds: 5));
    fail(reason);
  }

  Future<MailSubmission> send({String? id}) =>
      transfer.sender.submitRetainedEmail(
        messageId: id ?? row.id,
        account: this,
        descriptor: descriptor,
        access: this,
      );

  Future<({ProviderClaimState submission, bool recipientConfirmed})?>
  status() => transfer.sender.retainedEmailDelivery(
    messageId: row.id,
    descriptor: descriptor,
    access: this,
  );
}

class _IndependentRelays extends _FakeRelayClient {
  _IndependentRelays()
    : super(
        shouldBlackholeStore: (_, _, _, _, envelope) =>
            envelope.kind == 'attachment_offer' ||
            envelope.kind == 'attachment_blobs',
      );

  final puts = <String>[];
  final firstBlocks = <Uint8List>[];
  bool acceptInitialPair = false;

  @override
  Future<RelayHealthInfo> inspectHealth({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    Duration timeout = const Duration(seconds: 4),
    String? expectedIdentityPublicKeyBase64,
    void Function(void Function())? stageHealth,
  }) => super.inspectHealth(
    host: host,
    port: port,
    protocol: protocol,
    expectedIdentityPublicKeyBase64: base64Encode(
      List.filled(32, host.codeUnitAt(0)),
    ),
  );

  @override
  Future<bool> putBlob({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required String hash,
    required Uint8List bytes,
    required String secret,
    void Function(int)? onExpiry,
    Duration ttl = const Duration(hours: 24),
    Duration timeout = const Duration(seconds: 10),
    String? expectedIdentityPublicKeyBase64,
    String? ownerToken,
    bool Function()? stillAllowed,
  }) async {
    if (stillAllowed?.call() == false) return false;
    if (!puts.contains(host)) firstBlocks.add(bytes);
    puts.add(host);
    if ((!acceptInitialPair && host != 'third.test') ||
        blobHashOf(bytes) != hash) {
      return false;
    }
    if (blobExpiryMs case final expiry?) onExpiry?.call(expiry);
    return true;
  }
}

class _InterruptedRelay extends _FakeRelayClient {
  _InterruptedRelay()
    : super(
        shouldBlackholeStore: (_, _, _, _, envelope) =>
            envelope.kind == 'attachment_offer' ||
            envelope.kind == 'attachment_blobs',
      );

  final probes = <List<String>>[];
  Future<void>? waitForProbe;
  final probing = Completer<void>();

  @override
  Future<Set<String>> hasBlobs({
    required String host,
    required int port,
    PeerRouteProtocol protocol = PeerRouteProtocol.tcp,
    required List<String> hashes,
    required String secret,
    Duration timeout = const Duration(seconds: 6),
    String? expectedIdentityPublicKeyBase64,
    bool Function()? stillAllowed,
  }) async {
    expect(expectedIdentityPublicKeyBase64, isNotEmpty);
    final actual = await super.hasBlobs(
      host: host,
      port: port,
      protocol: protocol,
      hashes: hashes,
      secret: secret,
      expectedIdentityPublicKeyBase64: expectedIdentityPublicKeyBase64,
      stillAllowed: stillAllowed,
    );
    probes.add(hashes);
    if (probes.length == 2 && waitForProbe != null) {
      if (!probing.isCompleted) probing.complete();
      await waitForProbe;
    }
    return actual;
  }
}

class _CopyDialogs {
  final WidgetTester tester;
  final updates = _createUpdateService();
  final theme = app.ConestThemeController.memory();
  _CopyDialogs(this.tester) {
    addTearDown(updates.dispose);
    addTearDown(theme.dispose);
  }

  Future<void> open(MessengerController controller, String action) async {
    await tester.pumpWidget(
      MaterialApp(
        key: ValueKey(controller),
        home: ListenableBuilder(
          listenable: controller,
          builder: (context, _) => app.HomeScreen(
            controller: controller,
            updateService: updates,
            buildInfo: _createBuildInfo(),
            themeController: theme,
            palette: app.ConestPalette(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byIcon(Icons.menu).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final transfers = find.descendant(
      of: find.byType(Drawer),
      matching: find.text('Transfers'),
    );
    await tester.ensureVisible(transfers);
    await tester.tap(transfers);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final button = find.text(action);
    expect(button, findsOneWidget);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.widgetWithText(FilledButton, action), findsOneWidget);
  }

  Future<void> dismiss() async {
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(AlertDialog), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void registerProviderControllerCases() {
  const block = 128 * 1024;
  group('M53 cancellation during storage checks', () {
    test('a Matrix choice is withdrawn before local admission', () async {
      final storage = _ReviewStorage();
      final f = _TrialTransfer();
      await f.start(cachedOriginal: true, receiverStorage: storage.read);
      final review = f.receiver.reviewMatrixCopy(f.id)!;
      final choice = (await review.choices().toList()).single;
      await storage.dismiss(
        f.receiver,
        f.id,
        () => review.download(choice),
        review.close,
      );
      expect(choice.available, isFalse);
      expect(f.requests, 0);
      expect(f.api.downloads, 1);
      final next = f.receiver.reviewMatrixCopy(f.id)!;
      expect(
        await next.download((await next.choices().toList()).single),
        isTrue,
      );
      next.close();
      await _waitForIroh(() => f.receiver.attachmentAvailableLocally(f.id));
      expect(f.receiver.attachmentBytesFor(f.id), f.bytes);
      expect(f.requests, 0);
    });

    test(
      'a cancelled Matrix review releases its reader before storage responds',
      () async {
        final storage = _ReviewStorage();
        final f = _TrialTransfer();
        await f.start(cachedOriginal: true, receiverStorage: storage.read);
        final review = f.receiver.reviewMatrixCopy(f.id)!;
        final choice = (await review.choices().toList()).single;
        final cached = (await f.media.cachedOnly())!;
        final hash = base64Decode(f.message.attachment!.fileHashBase64);
        final worker = AttachmentBlockWorker();
        addTearDown(worker.close);
        Future<VerifiedCacheFile?> open() async {
          final selection = await VerifiedCacheFile.open(
            file: cached,
            size: f.bytes.length,
            block: block,
            expectedHash: hash,
            worker: worker,
            allowed: () => true,
            useNative: false,
          );
          if (selection != null) addTearDown(selection.close);
          return selection;
        }

        // Leave one reader for the reviewed original. Cancellation must return
        // that exact slot without waiting for an unrelated capacity check.
        for (var i = 1; i < VerifiedCacheFile.maxSelections; i++) {
          expect(await open(), isNotNull);
        }
        await storage.dismiss(
          f.receiver,
          f.id,
          () => review.download(choice),
          () async {
            expect(await open(), isNull);
            review.close();
            review.close();
            expect(await open(), isNotNull);
            expect(await open(), isNull);
          },
        );
        expect(f.requests, 0);
        expect(f.api.downloads, 1);
      },
    );

    test('a packed XMPP choice cannot start a peer request', () async {
      final storage = _ReviewStorage();
      final pair = _XmppCopyPair()..receiverStorage = storage.read;
      await pair.startCopy(true);
      expect(await pair.upload(), isTrue);
      await pair.arrive();
      final review = pair.receiver.reviewXmppCopy(pair.id)!;
      await storage.dismiss(
        pair.receiver,
        pair.id,
        () => pair.http.run(review.confirm),
        review.cancel,
      );
      expect(pair.http.gets, 0);
      expect(pair.requests, 0);
      pair.relay.shouldFailStore = null;
      await pair.receiver.acceptIncomingAttachment(pair.id);
      await pair.waitForDelivery();
      expect(pair.http.gets, 0);
    });

    test('a mailbox choice cannot start a peer request', () async {
      final storage = _ReviewStorage();
      final pair = _PersonalMailPair()..receiverStorage = storage.read;
      await pair.start();
      await pair.request();
      await pair.send();
      final review = pair.receiver.reviewEmailCopy(pair.id)!;
      await storage.dismiss(
        pair.receiver,
        pair.id,
        review.confirm,
        review.cancel,
      );
      expect(pair.server.readOnlySelections, 0);
      expect(pair.requests, 0);
      pair.relay.shouldFailStore = null;
      await pair.receiver.acceptIncomingAttachment(pair.id);
      await pair.waitForDelivery();
      expect(pair.server.readOnlySelections, 0);
      expect(pair.copies.single.deleted, isFalse);
    });
  });

  Future<
    ({
      String id,
      _InterruptedRelay relay,
      VaultStore vault,
      Directory root,
      MessengerController sender,
      Future<MessengerController> Function() reopen,
      void Function() stop,
    })
  >
  pendingSpool(
    Uint8List bytes, {
    DateTime Function()? nowProvider,
    EnergyPolicy? recoveryEnergy,
  }) async {
    final delay = MessengerController.blobLeaveDelay;
    MessengerController.blobLeaveDelay = const Duration(minutes: 2);
    addTearDown(() => MessengerController.blobLeaveDelay = delay);
    final relay = _InterruptedRelay()
      ..blobExpiryMs = DateTime.now()
          .add(const Duration(hours: 1))
          .millisecondsSinceEpoch;
    final vault = await _retainedTrialVault('conest-relay-upload-', false);
    final root = _tempDirRemovedAfterTest('conest-relay-spool-');
    Future<MessengerController> open(bool initial) => _createController(
      relayClient: relay,
      displayName: 'Sender',
      vaultStore: vault,
      attachmentRootProvider: () async => root,
      createIdentity: initial,
      nowProvider: nowProvider,
      lanAddresses: const [],
      energyPolicy: !initial && recoveryEnergy != null
          ? recoveryEnergy
          : EnergyPolicy.fixed(EnergyMode.unconstrained),
    );
    final sender = await open(true);
    var stopped = false;
    addTearDown(() {
      if (!stopped) sender.dispose();
    });
    final receiver = await _createController(
      relayClient: relay,
      displayName: 'Receiver',
      lanAddresses: const [],
    );
    addTearDown(receiver.dispose);
    await _pairControllers(sender, receiver);
    await sender.registerWithRelay(sender.identity!.configuredRelays.first);
    await _waitForIroh(() {
      unawaited(sender.pollNow());
      unawaited(receiver.pollNow());
      return sender.contacts.single.featureCapabilities.contains(
        ApplicationCapability.relayBlobAttachmentsV1,
      );
    });
    await sender.sendAttachment(
      contact: sender.contacts.single,
      bytes: bytes,
      fileName: 'resume.bin',
    );
    final id = sender
        .messagesFor(receiver.identity!.deviceId)
        .singleWhere((message) => message.hasAttachment)
        .attachment!
        .id;
    await sender.flushPendingChanges();
    return (
      id: id,
      relay: relay,
      vault: vault,
      root: root,
      sender: sender,
      reopen: () => open(false),
      stop: () {
        sender.dispose();
        stopped = true;
      },
    );
  }

  test(
    'M53 relay upload resumes only confirmed blocks after an interrupted PUT',
    () async {
      final s = await pendingSpool(Uint8List(66 * block + 5));
      final id = s.id;
      final sender = s.sender;
      final relay = s.relay;
      final vault = s.vault;
      final waiting = Completer<void>();
      final release = Completer<void>();
      final interrupted = Completer<void>();
      final settle = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
        if (!settle.isCompleted) settle.complete();
      });
      var puts = 0;
      relay.afterBlobPut = () async {
        if (++puts == 64) {
          waiting.complete();
          await release.future;
        } else if (puts == 65 || puts == 66) {
          if (puts == 66) interrupted.complete();
          await settle.future;
        }
      };
      final first = sender.leaveBlobsForTesting(id);
      await waiting.future.timeout(const Duration(seconds: 15));
      expect(
        (await vault.load()).transferSessions.single.relayUploadProgress,
        isNull,
      );
      release.complete();
      await interrupted.future.timeout(const Duration(seconds: 5));
      final pending = (await vault.load()).transferSessions.single;
      expect(pending.relayBlobOffer, isNull);
      expect(pending.relayUploadProgress?['through'], 64);
      expect(pending.completedChunks, isEmpty);
      expect(pending.bytesTransferred, 0);
      expect(sender.relayCopyAnnounced(id), isFalse);
      final prefix = relay.blobs.keys.take(64).toList();
      s.stop();
      settle.complete();
      await first;
      expect(relay.blobDeletes, isEmpty);
      expect(puts, 66);

      // An in-flight query from a retired interface grants no later PUT.
      final blocked = await s.reopen();
      final resumeProbe = Completer<void>();
      relay.waitForProbe = resumeProbe.future;
      final attempt = blocked.leaveBlobsForTesting(id);
      try {
        await relay.probing.future.timeout(const Duration(seconds: 5));
        blocked.onConnectivityChanged(interfaceLabel: 'wifi,metered');
      } finally {
        resumeProbe.complete();
        await attempt;
        blocked.dispose();
      }
      expect(puts, 66);
      expect(relay.probes, hasLength(2));
      expect(relay.blobDeletes, isEmpty);
      relay.waitForProbe = null;
      relay.probes.clear();
      // The local checkpoint is only a hint. A missing piece takes the
      // ordinary PUT path even with a matching private record.
      relay.blobs.remove(prefix[7]);
      relay.blobSecrets.remove(prefix[7]);
      final reopened = await s.reopen();
      _disposeAfterTrialSaves(reopened);
      expect(reopened.relayCopyAnnounced(id), isFalse);
      puts = 0;
      relay.afterBlobPut = () async {
        puts++;
      };
      await reopened.leaveBlobsForTesting(id);
      expect(reopened.relayCopyAnnounced(id), isTrue);
      expect(relay.probes.expand((names) => names), orderedEquals(prefix));
      expect(relay.probes, hasLength(8));
      expect(
        puts,
        4,
        reason: 'one missing, two uncertain and one remaining block',
      );
      expect(relay.blobs, hasLength(67));
      expect(relay.blobDeletes, isEmpty);
      final complete = (await vault.load()).transferSessions.single;
      expect(complete.relayUploadProgress, isNull);
      expect(complete.relayBlobOffer, isNotNull);
      expect(complete.completedChunks, isEmpty);
      expect(complete.bytesTransferred, 0);
      // Only after the complete announcement can terminal cleanup include
      // the reused names together with the four new PUTs.
      await reopened.cancelTransfer(id);
      await _waitForIroh(() => relay.blobDeletes.length == 67);
      expect(relay.blobDeleteBatches, [64, 3]);
      expect(relay.blobs, isEmpty);
    },
  );

  for (final event in [
    'explicit retry',
    'registration refresh',
    'half-finished pair',
    'network change',
    'permission change',
    'saver transition',
    'legacy undated offer',
    'signed expiry',
    'elapsed minute',
    'clock correction',
    'damaged reply',
    'restart',
  ]) {
    test('M53 relay spool GET after $event', () async {
      var elapsed = Duration.zero;
      const plugged = PowerState(charging: true, hasBattery: true);
      final power = _MutablePower(plugged);
      final energy = EnergyPolicy(source: power, isPhone: false);
      if (event == 'saver transition') await energy.refresh(force: true);
      final bytes = Uint8List(10 * block + 5);
      for (var i = 0; i <= 10; i++) {
        bytes[i * block] = 100 + i;
      }
      final s = await pendingSpool(
        bytes,
        nowProvider: () => DateTime.now().add(elapsed),
        recoveryEnergy: event == 'saver transition' ? energy : null,
      );
      final id = s.id;
      final relay = s.relay;
      final vault = s.vault;
      if (event == 'legacy undated offer') relay.blobExpiryMs = null;
      await s.sender.leaveBlobsForTesting(id);
      expect(s.sender.relayCopyAnnounced(id), isTrue);
      await s.sender.flushPendingChanges();
      final saved = (await vault.load()).transferSessions.single;
      final spool = File(p.join(s.root.path, saved.relativePath));
      s.stop();
      await spool.delete();
      var sender = await s.reopen();
      addTearDown(() async {
        try {
          await sender.flushPendingChanges();
        } finally {
          sender.dispose();
        }
      });
      expect(sender.transferSnapshotFor(id)?.phase, TransferPhase.failed);
      if (event == 'signed expiry') {
        elapsed = const Duration(minutes: 59, seconds: 30);
      }
      Uint8List? first;
      relay.tamperBlobs = (answer) {
        first ??= answer;
        if (event == 'damaged reply') {
          if (relay.blobGets == 10) answer[0] ^= 1;
        } else if (relay.blobGets == (event == 'half-finished pair' ? 4 : 9)) {
          relay.holdBlobGets = true;
        }
        return answer;
      };
      sender.retryAttachment(id);
      await _waitForIroh(
        () =>
            relay.blobGets >= (event == 'half-finished pair' ? 5 : 10) &&
            sender.relayRecoveryVerifiedBytes(id) == null,
        reason: 'interrupted spool recovery did not stop',
      );
      expect(await spool.exists(), isFalse);
      expect(await spool.parent.list().toList(), isEmpty);
      expect(sender.attachmentAvailableLocally(id), isFalse);
      await sender.flushPendingChanges();
      final pending = (await vault.load()).transferSessions.single;
      expect(pending.completedChunks, isEmpty);
      expect(pending.bytesTransferred, 0);
      var before = relay.blobGets;
      first![0] ^= 1; // The transport can reuse its original response buffer.
      relay.holdBlobGets = false;
      relay.tamperBlobs = null;
      switch (event) {
        case 'registration refresh':
          await sender.registerWithRelay(
            sender.identity!.configuredRelays.first,
          );
        case 'network change':
          sender.onConnectivityChanged(interfaceLabel: 'none');
          sender.onConnectivityChanged(interfaceLabel: 'wifi');
        case 'permission change':
          final prefs = sender.identity!.connectivity;
          await sender.updateGlobalConnectivity(
            prefs.copyWith(onlineEnabled: false),
          );
          await sender.updateGlobalConnectivity(prefs);
        case 'elapsed minute':
          // A second interruption within the window cannot extend its lease.
          elapsed = const Duration(seconds: 40);
          relay.holdBlobGets = true;
          sender.retryAttachment(id);
          await _waitForIroh(
            () =>
                relay.blobGets > before &&
                sender.relayRecoveryVerifiedBytes(id) == null,
          );
          expect(relay.blobGets - before, 1);
          before = relay.blobGets;
          relay.holdBlobGets = false;
          elapsed = const Duration(seconds: 61);
        case 'signed expiry':
          elapsed = const Duration(hours: 1, seconds: 1);
          sender.retryAttachment(id);
          await _waitForIroh(
            () => sender.relayRecoveryVerifiedBytes(id) == null,
          );
          expect(relay.blobGets, before);
          expect(await spool.parent.list().toList(), isEmpty);
          expect(sender.attachmentAvailableLocally(id), isFalse);
          return;
        case 'clock correction':
          elapsed = const Duration(seconds: -61);
        case 'saver transition':
          power.state = const PowerState(
            charging: true,
            hasBattery: true,
            batterySaver: true,
          );
          await energy.refresh(force: true);
          power.state = plugged;
          await energy.refresh(force: true);
        case 'restart':
          sender.dispose();
          sender = await s.reopen();
      }
      final gate = Completer<void>();
      relay.blobReadGate = gate.future;
      final retained = switch (event) {
        'explicit retry' || 'registration refresh' => 8,
        'half-finished pair' => 3,
        _ => 0,
      };
      try {
        expect(relay.blobGets, before);
        sender.retryAttachment(id);
        await _waitForIroh(() => relay.blobGets > before);
        expect(
          relay.blobGets - before,
          1,
          reason: 'a fresh relay proof is required',
        );
        expect(sender.relayRecoveryVerifiedBytes(id), retained * block);
      } finally {
        gate.complete();
      }
      await _waitForIroh(() => sender.attachmentAvailableLocally(id));
      expect(relay.blobGets - before, 11 - retained);
      expect(relay.blobDeletes, isEmpty);
      expect(await spool.readAsBytes(), bytes);
    });
  }

  test(
    'M53 resume across carriers serves only the current request window',
    () async {
      var now = DateTime.now().toUtc();
      final relay = _FakeRelayClient(
        shouldBlackholeStore: (_, _, _, _, envelope) =>
            envelope.kind.startsWith('attachment_'),
      );
      final sender = await _createController(
        relayClient: relay,
        displayName: 'Sender',
        nowProvider: () => now,
        lanAddresses: const [],
      );
      _disposeAfterTrialSaves(sender);
      final receiver = await _createController(
        relayClient: relay,
        displayName: 'Receiver',
        lanAddresses: const [],
      );
      _disposeAfterTrialSaves(receiver);
      await _pairControllers(sender, receiver);
      await sender.sendAttachment(
        contact: sender.contacts.single,
        bytes: Uint8List(10 * block),
        fileName: 'paused.bin',
      );
      final descriptor = sender
          .messagesFor(receiver.identity!.deviceId)
          .singleWhere((message) => message.hasAttachment)
          .attachment!;
      expect(descriptor.chunkSize, block);
      final id = descriptor.id;
      final crypto = CryptoService(identityProvider: () => receiver.identity!);
      final target = sender.identity!.deviceId;
      var serial = 0;
      Future<void> deliver(String kind, Map<String, Object> values) async {
        final envelope = await crypto.encryptPayloadEnvelope(
          kind: kind,
          messageId: 'mixed-routes-${++serial}',
          conversationId: crypto.conversationIdFor(target),
          senderAccountId: receiver.identity!.accountId,
          senderDeviceId: receiver.identity!.deviceId,
          recipientDeviceId: target,
          contact: receiver.contacts.single,
          plaintext: jsonEncode({'attachmentId': id, ...values}),
        );
        expect(await sender.processEnvelopesForTesting([envelope]), 1);
      }

      Future<void> pause(bool value) =>
          deliver('attachment_pause_control', {'paused': value});
      Future<void> request(int index) =>
          deliver('attachment_chunk_request', {'index': index});
      Iterable<RelayEnvelope> chunks() =>
          relay.storedEnvelopes.where((e) => e.kind == 'attachment_chunk');
      var fresh = 0;
      Future<void> stale() async {
        await pause(false);
        // A new, distinct block must still flow. Its completed read also
        // drains any prior request serialized on the same spool.
        await request(9);
        expect(chunks().length, ++fresh);
      }

      // Neither a later resume nor a duplicate request extends a prior turn.
      await pause(true);
      await request(8);
      now = now.add(const Duration(seconds: 4));
      await request(8);
      now = now.add(const Duration(seconds: 1));
      await stale();
      await pause(true);
      await request(8);
      now = now.subtract(const Duration(milliseconds: 1));
      await stale();
      await pause(true);
      await request(8);
      await sender.pauseAttachment(id);
      await sender.resumeAttachment(id);
      await stale();
      await pause(true);
      await request(8);
      final initial = sender.identity!.connectivity;
      await sender.updateGlobalConnectivity(
        initial.copyWith(
          contentRefusals: initial.contentRefusals.withRefused(
            TransportKind.lan,
            ContentClass.fileMedium,
            true,
          ),
        ),
      );
      await stale();
      await pause(true);
      await request(8);
      sender.onConnectivityChanged(interfaceLabel: 'wifi,metered');
      await stale();

      // The normal direct window is eight requests. Duplicates, malformed
      // limits and an index past the end must not displace any of them.
      await pause(true);
      await deliver('attachment_chunk_request', {
        'index': 8,
        'maxIrohBytes': -1,
      });
      await request(-1);
      await request(10);
      await request(0);
      for (var index = 0; index < 9; index++) {
        await request(index);
      }
      expect(chunks().length, fresh);
      await pause(false);
      await _waitForIroh(() => chunks().length >= fresh + 8);
      await pause(false);
      await request(9);
      final sent = <int>[];
      for (final envelope in chunks().toList()) {
        final decoded = await crypto.decryptMessage(
          contact: receiver.contacts.single,
          envelope: envelope,
        );
        sent.add(jsonDecode(decoded)['index'] as int);
      }
      expect(sent..sort(), [
        0,
        1,
        2,
        3,
        4,
        5,
        6,
        7,
        ...List.filled(fresh + 1, 9),
      ]);
    },
  );

  group('M53 personal mailbox', () {
    testWidgets('Transfers shows both mailboxes before each choice', (
      tester,
    ) async {
      final pair = _PersonalMailPair();
      await tester.runAsync(pair.start);
      final dialogs = _CopyDialogs(tester);
      Future<void> open(
        MessengerController controller,
        String action,
        String info,
      ) async {
        await dialogs.open(controller, action);
        final dialog = find.byType(AlertDialog);
        for (final text in [
          '${_PersonalMailPair.from} → ${_PersonalMailPair.to}',
          'private-report.bin',
          info,
        ]) {
          expect(
            find.descendant(of: dialog, matching: find.textContaining(text)),
            findsOneWidget,
          );
        }
        expect(pair.server.readOnlySelections, 0);
      }

      await open(pair.receiver, 'Request email copy', '15 minutes');
      await dialogs.dismiss();
      expect(pair.sender.emailCopyAction(pair.id), isNull);
      await tester.runAsync(pair.request);
      await open(pair.sender, 'Send email copy', 'may keep the message');
      await dialogs.dismiss();
      expect(pair.copies, isEmpty);
      await tester.runAsync(pair.send);
      await open(pair.receiver, 'Download email copy', 'stay in your inbox');
      await tester.runAsync(pair.receiver.disableEmailCarrier);
      await tester.pump();
      expect(find.textContaining('no longer available'), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Download email copy'),
      );
      expect(button.onPressed, isNull);
      await dialogs.dismiss();
      expect(pair.server.readOnlySelections, 0);
      expect(pair.copies.single.deleted, isFalse);
      expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
    });

    for (final step in ['request', 'send', 'download']) {
      for (final event in ['expiry', 'rewind']) {
        test('$step approval stays retired after $event', () async {
          final pair = _PersonalMailPair();
          await pair.start();
          if (step != 'request') await pair.request();
          if (step == 'download') await pair.send();
          final owner = step == 'send' ? pair.sender : pair.receiver;
          final review = owner.reviewEmailCopy(pair.id)!;
          pair.elapsed = const Duration(minutes: 3);
          expect(review.available, isTrue);
          // A backward step can stay inside the original request window.
          pair.elapsed = event == 'expiry'
              ? const Duration(minutes: 16)
              : const Duration(minutes: 1);
          expect(review.available, isFalse);
          pair.elapsed = const Duration(minutes: 4);
          expect(review.available, isFalse);
          expect(await review.confirm(), isFalse);
          review.cancel();
          if (step == 'request') {
            expect(owner.emailCopyAction(pair.id), RetainedEmailAction.request);
          } else {
            expect(owner.emailCopyAction(pair.id), isNull);
          }
          expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
          expect(pair.copies.length, step == 'download' ? 1 : 0);
          expect(pair.server.readOnlySelections, 0);
          expect(pair.copies.any((mail) => mail.deleted), isFalse);
        });
      }
    }

    test('a receiver request and two approvals precede delivery', () async {
      final pair = _PersonalMailPair();
      await pair.start(size: 128 * 1024);
      final sender = pair.sender;
      final receiver = pair.receiver;
      final id = pair.id;
      expect(sender.emailCopyAction(id), isNull);
      final first = receiver.reviewEmailCopy(id)!;
      first.cancel();
      expect(await first.confirm(), isFalse);
      expect(pair.copies, isEmpty);
      await pair.request();
      expect(pair.copies, isEmpty);
      final review = sender.reviewEmailCopy(id)!;
      review.cancel();
      expect(await review.confirm(), isFalse);
      expect(pair.copies, isEmpty);
      await pair.send();
      final copy = pair.copies.single;
      final raw = latin1.decode(copy.raw);
      for (final blocked in [
        'private-report.bin',
        id,
        pair.row.id,
        pair.row.attachment!.encryptionKeyBase64,
        pair.row.attachment!.fileHashBase64,
      ]) {
        expect(raw, isNot(contains(blocked)));
      }
      final notices = pair.relay.storedEnvelopes.where(
        (e) => e.kind == 'attachment_blobs',
      );
      expect(notices, hasLength(2));
      for (final envelope in notices) {
        expect(envelope.ciphertextBase64, isNotEmpty);
        expect(envelope.payloadBase64, isNull);
        expect(jsonEncode(envelope), isNot(contains('personal.test')));
      }
      expect(pair.row.state.awaitsRecipientAck, isTrue);
      final download = receiver.reviewEmailCopy(id)!;
      expect(download.action, RetainedEmailAction.download);
      download.cancel();
      expect(await download.confirm(), isFalse);
      expect(pair.server.readOnlySelections, 0);
      expect(pair.server.fetched, isNot(contains(copy.uid)));
      expect(receiver.attachmentAwaitingAcceptance(id), isTrue);
      expect(await receiver.reviewEmailCopy(id)!.confirm(), isTrue);
      await pair.waitForDelivery();
      expect(pair.requests, 0);
      expect(pair.server.readOnlySelections, 1);
      expect(pair.server.objectSearches, 1);
      expect(pair.server.headersPeeked, [copy.uid]);
      expect(pair.server.fetched.where((uid) => uid == copy.uid), [copy.uid]);
      expect(pair.copies.single, same(copy));
      expect(copy.deleted, isFalse);
      expect(sender.emailCopyAction(id), isNull);
      expect(receiver.emailCopyAction(id), isNull);
    });

    test('a late SMTP go-ahead cannot release the sealed body', () async {
      final pair = _PersonalMailPair();
      await pair.start();
      await pair.request();
      var advanced = false;
      pair.server.beforeDataReply = () {
        pair.server.beforeDataReply = null;
        advanced = true;
        pair.elapsed += const Duration(seconds: 60);
      };
      final pending = pair.sender.reviewEmailCopy(pair.id)!.confirm();
      expect(await pending, isFalse);
      expect(advanced, isTrue);
      expect(pair.copies, isEmpty);
      expect(pair.sender.emailCopyAction(pair.id), isNull);
      await pair.receiver.pollNow();
      expect(pair.receiver.emailCopyAction(pair.id), isNull);
      expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
      expect(pair.server.readOnlySelections, 0);
      expect(pair.row.state.awaitsRecipientAck, isTrue);
    });

    test(
      'a lost SMTP reply cannot trigger a second send after restart',
      () async {
        final pair = _PersonalMailPair();
        await pair.start();
        await pair.request();
        final sender = pair.sender;
        final receiver = pair.receiver;
        final id = pair.id;
        pair.server.loseNextCopyReply = true;
        expect(await sender.reviewEmailCopy(id)!.confirm(), isFalse);
        expect(pair.server.loseNextCopyReply, isFalse);
        final copy = pair.copies.single;
        expect(pair.row.state.awaitsRecipientAck, isTrue);
        expect(sender.emailCopyAction(id), isNull);
        expect(receiver.emailCopyAction(id), isNull);
        await sender.flushPendingChanges();
        await sender.initialize(requireUnlock: true);
        await sender.resumeAttachment(id);
        await _waitForIroh(
          () => sender.emailChannel?.state == EmailCarrierState.connected,
        );
        expect(sender.emailCopyAction(id), isNull);
        // Reconstructing the receiver's request and the sender's active
        // transfer must not grant a second handoff against an uncertain claim.
        receiver.onConnectivityChanged(interfaceLabel: 'none');
        receiver.onConnectivityChanged(interfaceLabel: 'wifi');
        await _waitForIroh(
          () => receiver.emailChannel?.state == EmailCarrierState.connected,
        );
        await pair.request();
        expect(await sender.reviewEmailCopy(id)!.confirm(), isFalse);
        expect(pair.copies.single, same(copy));
        expect(copy.deleted, isFalse);
        expect(pair.row.state.awaitsRecipientAck, isTrue);
        expect(pair.server.readOnlySelections, 0);
        expect(receiver.attachmentAwaitingAcceptance(id), isTrue);
      },
    );

    for (final reason in [
      'disabled sender',
      'disabled receiver',
      'chatmail sender',
      'chatmail receiver',
      'metered receiver',
      'two blocks',
    ]) {
      test('ordinary file delivery survives $reason', () async {
        final pair = _PersonalMailPair();
        await pair.start(
          senderEnabled: reason != 'disabled sender',
          receiverEnabled: reason != 'disabled receiver',
          chatmail: switch (reason) {
            'chatmail sender' => _PersonalMailPair.from,
            'chatmail receiver' => _PersonalMailPair.to,
            _ => null,
          },
          size: reason == 'two blocks' ? 131073 : 1701,
        );
        if (reason == 'metered receiver') {
          pair.receiver.onConnectivityChanged(interfaceLabel: 'wifi,metered');
        }
        if (reason == 'disabled sender' || reason == 'chatmail sender') {
          expect(
            await pair.receiver.reviewEmailCopy(pair.id)!.confirm(),
            isTrue,
          );
          await pair.sender.pollNow();
        }
        expect(pair.receiver.emailCopyAction(pair.id), isNull);
        expect(pair.sender.emailCopyAction(pair.id), isNull);
        pair.relay.shouldFailStore = null;
        await pair.receiver.acceptIncomingAttachment(pair.id);
        await pair.waitForDelivery();
        expect(pair.copies, isEmpty);
        expect(pair.server.readOnlySelections, 0);
      });
    }

    for (final change in [
      'expiry',
      'network',
      'pause',
      'permission',
      'power',
    ]) {
      test('a stale sender review cannot survive $change', () async {
        final pair = _PersonalMailPair();
        const plugged = PowerState(charging: true, hasBattery: true);
        final power = _MutablePower(plugged);
        final energy = EnergyPolicy(source: power, isPhone: false);
        await energy.refresh(force: true);
        await pair.start(senderEnergy: energy);
        await pair.request();
        final sender = pair.sender;
        final review = sender.reviewEmailCopy(pair.id)!;
        switch (change) {
          case 'expiry':
            pair.elapsed += const Duration(minutes: 16);
          case 'network':
            sender.onConnectivityChanged(interfaceLabel: 'none');
            sender.onConnectivityChanged(interfaceLabel: 'wifi');
          case 'pause':
            await sender.pauseAttachment(pair.id);
            await sender.resumeAttachment(pair.id);
          case 'permission':
            final before = sender.identity!.connectivity;
            await sender.updateGlobalConnectivity(
              before.copyWith(onlineEnabled: false),
            );
            await sender.updateGlobalConnectivity(before);
          case 'power':
            power.state = const PowerState(
              charging: true,
              hasBattery: true,
              batterySaver: true,
            );
            await energy.refresh(force: true);
            power.state = plugged;
            await energy.refresh(force: true);
        }
        expect(review.available, isFalse);
        expect(await review.confirm(), isFalse);
        review.cancel();
        expect(pair.copies, isEmpty);
        expect(pair.server.readOnlySelections, 0);
      });
    }

    test('an alias refresh keeps the same approved mailbox', () async {
      final pair = _PersonalMailPair();
      await pair.start();
      await pair.request();
      await pair.send();
      final receiver = pair.receiver;
      final original = receiver.contacts.single;
      pair.server.beforeHeaderFetch = (_) => receiver.updateContactProfile(
        deviceId: original.deviceId,
        alias: 'A new label',
        bio: '',
      );
      expect(await receiver.reviewEmailCopy(pair.id)!.confirm(), isTrue);
      await pair.waitForDelivery();
      expect(receiver.contacts.single.alias, 'A new label');
      expect(receiver.contacts.single, isNot(same(original)));
      expect(pair.requests, 0);
      expect(pair.server.readOnlySelections, 1);
      expect(pair.copies.single.deleted, isFalse);
    });

    test('a signing key change before the body revokes the read', () async {
      final pair = _PersonalMailPair();
      await pair.start();
      await pair.request();
      await pair.send();
      final receiver = pair.receiver;
      final original = receiver.contacts.single;
      final copy = pair.copies.single;
      final changed = Completer<void>();
      pair.server.beforeHeaderFetch = (_) async {
        await receiver.setContactSigningKeyForTesting(
          original.deviceId,
          receiver.identity!.signingPublicKeyBase64!,
        );
        changed.complete();
      };
      expect(await receiver.reviewEmailCopy(pair.id)!.confirm(), isTrue);
      await changed.future.timeout(const Duration(seconds: 5));
      await _waitForIroh(() => pair.requests > 0);
      expect(pair.server.readOnlySelections, 1);
      expect(pair.server.fetched, isNot(contains(copy.uid)));
      expect(receiver.attachmentAvailableLocally(pair.id), isFalse);
      expect(pair.row.state.awaitsRecipientAck, isTrue);
      expect(copy.deleted, isFalse);
    });

    test('a signed notice cannot satisfy a later receiver request', () async {
      final pair = _PersonalMailPair();
      await pair.start();
      await pair.request();
      final receiver = pair.receiver;
      final sender = pair.sender;
      final id = pair.id;
      final queued = Completer<void>();
      final deliver = Completer<void>();
      pair.relay.storeGateFor = (envelope) {
        if (envelope.kind != 'attachment_blobs' ||
            envelope.senderDeviceId != sender.identity!.deviceId) {
          return null;
        }
        if (!queued.isCompleted) queued.complete();
        return deliver.future;
      };
      final sending = sender.reviewEmailCopy(id)!.confirm();
      try {
        await queued.future.timeout(const Duration(seconds: 5));
        expect(pair.copies, hasLength(1));
        receiver.onConnectivityChanged(interfaceLabel: 'none');
        receiver.onConnectivityChanged(interfaceLabel: 'wifi');
        await _waitForIroh(
          () => receiver.emailCopyAction(id) == RetainedEmailAction.request,
        );
        expect(await receiver.reviewEmailCopy(id)!.confirm(), isTrue);
      } finally {
        deliver.complete();
      }
      expect(await sending, isTrue);
      await receiver.pollNow();
      expect(receiver.emailCopyAction(id), isNull);
      expect(receiver.attachmentAwaitingAcceptance(id), isTrue);
      expect(pair.server.readOnlySelections, 0);
      expect(pair.copies.single.deleted, isFalse);
    });

    for (final stopMail in [false, true]) {
      test(
        'pause retires a blocked inbox read and resumes via the peer, mail paused=$stopMail',
        () async {
          final pair = _PersonalMailPair();
          await pair.start();
          await pair.request();
          await pair.send();
          final receiver = pair.receiver;
          final id = pair.id;
          final copy = pair.copies.single;
          final reading = Completer<void>();
          final reply = Completer<void>();
          pair.server.beforeBodyFetch = (message) async {
            if (identical(message, copy)) {
              if (!reading.isCompleted) reading.complete();
              await reply.future;
            }
          };
          try {
            expect(await receiver.reviewEmailCopy(id)!.confirm(), isTrue);
            await reading.future.timeout(const Duration(seconds: 5));
            await receiver.pauseAttachment(id);
          } finally {
            reply.complete();
          }
          // The returning peer command is valid only after the sender has
          // actually observed the pause. A paced account may still be
          // delivering that control while the local inbox closes.
          await _waitForIroh(() {
            unawaited(pair.sender.pollNow());
            return pair.sender.pauseStateFor(id)?.pausedByPeer == true;
          }, reason: 'Sender did not observe the pause');
          expect(receiver.pauseStateFor(id)?.pausedByMe, isTrue);
          expect(receiver.attachmentAvailableLocally(id), isFalse);
          expect(pair.row.state.awaitsRecipientAck, isTrue);
          if (stopMail) {
            await receiver.setCarrierPaused(TransportKind.deltaChat, true);
          }
          pair.relay.shouldFailStore = (_, _, _, _, envelope) {
            if (envelope.kind == 'attachment_chunk_request') pair.requests++;
            return false;
          };
          final resumeHeld = Completer<void>();
          final releaseResume = Completer<void>();
          if (!stopMail) {
            pair.server.beforeBodyFetch = (message) async {
              if (!message.isPersonalCopy &&
                  pair.server.mailboxes[_PersonalMailPair.from]!.contains(
                    message,
                  )) {
                if (!resumeHeld.isCompleted) resumeHeld.complete();
                await releaseResume.future;
              }
            };
          }
          try {
            await receiver.resumeAttachment(id);
            if (!stopMail) {
              await resumeHeld.future.timeout(const Duration(seconds: 5));
              await _waitForIroh(() => pair.requests != 0);
              await pair.sender.pollNow();
              await pair.sender.pollNow();
              expect(pair.sender.pauseStateFor(id)?.pausedByPeer, isTrue);
              expect(
                pair.relay.storedEnvelopes.where(
                  (e) => e.kind == 'attachment_chunk',
                ),
                isEmpty,
              );
              expect(
                pair.relay._queues[pair.sender.identity!.deviceId]!.where(
                  (e) => e.kind == 'attachment_chunk_request',
                ),
                isEmpty,
              );
            }
          } finally {
            releaseResume.complete();
          }
          await pair.waitForDelivery();
          expect(pair.requests, greaterThan(0));
          if (stopMail) {
            expect(
              pair.relay.storedEnvelopes.where(
                (e) => e.kind == 'attachment_complete',
              ),
              isNotEmpty,
            );
          }
          expect(pair.server.readOnlySelections, 1);
          expect(pair.server.fetched.where((uid) => uid == copy.uid), [
            copy.uid,
          ]);
          expect(copy.deleted, isFalse);
        },
      );
    }

    test('a damaged stored block falls back to the original peer', () async {
      final pair = _PersonalMailPair();
      await pair.start();
      await pair.request();
      await pair.send();
      final copy = pair.copies.single;
      final offset = latin1.decode(copy.raw).indexOf('\r\n\r\n') + 4;
      copy.raw[offset] = copy.raw[offset] == 65 ? 66 : 65;
      pair.relay.shouldFailStore = (_, _, _, _, envelope) {
        if (envelope.kind == 'attachment_chunk_request') pair.requests++;
        return false;
      };
      expect(await pair.receiver.reviewEmailCopy(pair.id)!.confirm(), isTrue);
      await pair.waitForDelivery();
      expect(pair.requests, greaterThan(0));
      expect(pair.server.readOnlySelections, 1);
      expect(copy.deleted, isFalse);
      expect(pair.copies.single, same(copy));
    });
  });

  group('M53 XMPP retained copy', () {
    testWidgets('Transfers asks before disclosure and retires a stale choice', (
      tester,
    ) async {
      final pair = _XmppCopyPair();
      await tester.runAsync(pair.start);
      final dialogs = _CopyDialogs(tester);
      Future<void> open(MessengerController controller, String action) async {
        await dialogs.open(controller, action);
        expect(find.text('upload.xmpp.test'), findsOneWidget);
        expect(find.textContaining('piece.bin'), findsNothing);
        // The transfer tile underneath may show its ordinary relay route.
        // The dialog exposes no URL, and the private slot appears nowhere.
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('https://'),
          ),
          findsNothing,
        );
        expect(find.textContaining('https://upload.xmpp.test'), findsNothing);
      }

      await open(pair.sender, 'Offer an XMPP copy');
      expect(find.text('sender@xmpp.test'), findsOneWidget);
      expect(find.textContaining('service may keep'), findsOneWidget);
      await dialogs.dismiss();
      expect(pair.network.uploads, isEmpty);
      expect(pair.http.opened, 0);
      await tester.runAsync(() async {
        expect(await pair.upload(), isTrue);
        await pair.arrive();
      });
      await open(pair.receiver, 'Download via XMPP');
      expect(find.text('receiver@xmpp.test'), findsOneWidget);
      expect(find.textContaining('see when you connect'), findsOneWidget);
      await tester.runAsync(pair.receiver.disableXmppChats);
      await tester.pump();
      expect(
        find.textContaining('regular transfer is still available'),
        findsOneWidget,
      );
      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Download via XMPP'),
      );
      expect(button.onPressed, isNull);
      await dialogs.dismiss();
      expect(pair.http.gets, 0);
      expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
    });

    test(
      'a notice needs the authenticated dispatcher and exact offer',
      () async {
        final pair = _XmppCopyPair();
        await pair.start();
        final sender = pair.sender.identity!;
        final recipient = pair.receiver.identity!.deviceId;
        final now = pair.now.millisecondsSinceEpoch;
        final fields = <String, dynamic>{
          'transfer': pair.id,
          'object': 'block0',
          'message': pair.row.id,
          'recipient': recipient,
          'length': pair.bytes.length + 16,
          'digest': 'a' * 64,
          'expiresAtMs': now + 600000,
          'url': 'https://upload.xmpp.test/get/opaque?key=private',
        };
        // The deployed relay handler by itself conveys no peer authority.
        pair.receiver.handleBlobAnnouncementForTesting(sender.deviceId, {
          'retainedXmppV1': fields,
        });
        expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);

        final crypto = CryptoService(identityProvider: () => sender);
        var index = 0;
        for (final change in <Map<String, dynamic>>[
          {'recipient': sender.deviceId},
          {'object': 'other'},
          {'message': 'other'},
          {'transfer': 'other'},
          {'length': pair.bytes.length},
          {'digest': 'a' * 63},
          {'expiresAtMs': now - 1},
          {'expiresAtMs': now + 3600000},
          {'url': 'http://upload.xmpp.test/get/opaque'},
          {'url': 'https://other.test/get/opaque'},
          {'url': 'https://upload.xmpp.test:444/get/opaque'},
          {'url': 'https://sender@upload.xmpp.test/get/opaque'},
          {'url': 'https://upload.xmpp.test/get/opaque#extra'},
          {'url': 'https://upload.xmpp.test/get/opaque\n'},
          {'extra': 'field'},
          {},
        ]) {
          final envelope = await crypto.encryptPayloadEnvelope(
            kind: 'attachment_blobs',
            messageId: 'ablob-case-${index++}',
            conversationId: crypto.conversationIdFor(recipient),
            senderAccountId: sender.accountId,
            senderDeviceId: sender.deviceId,
            recipientDeviceId: recipient,
            contact: pair.sender.contacts.single,
            plaintext: jsonEncode({
              'retainedXmppV1': {...fields, ...change},
              if (change.isEmpty) 'attachmentId': pair.id,
            }),
          );
          expect(await pair.receiver.processEnvelopesForTesting([envelope]), 1);
          expect(
            pair.receiver.canReviewXmppCopy(pair.id),
            isFalse,
            reason: 'case $index',
          );
        }
        expect(pair.http.opened, 0);
        expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
        expect(await pair.upload(), isTrue);
        await pair.arrive();
        expect(pair.http.gets, 0);
        expect(pair.relay.blobGets, 0);
      },
    );

    test('only an approved encrypted notice can deliver the file', () async {
      final pair = _XmppCopyPair();
      const read = 'https://upload.xmpp.test/get/opaque?key=private';
      pair.network.providerGetUrl = read;
      await pair.start();
      expect(await pair.upload(), isTrue);
      expect(pair.network.uploads, [(read, 'piece.bin')]);
      expect(pair.http.puts, 1);
      expect(pair.http.putUrl.toString(), 'https://upload.xmpp.test/put/0');
      expect(pair.http.putHeaders, {'authorization': 'Basic token0'});
      expect(pair.http.stored, hasLength(pair.bytes.length + 16));
      expect(pair.http.stored!.take(pair.bytes.length), isNot(pair.bytes));
      expect(pair.sender.canReviewXmppCopy(pair.id), isFalse);
      expect(pair.row.state.awaitsRecipientAck, isTrue);
      await pair.arrive();
      final notices = pair.relay.storedEnvelopes
          .where((e) => e.kind == 'attachment_blobs')
          .toList();
      expect(notices, isNotEmpty);
      for (final notice in notices) {
        expect(notice.ciphertextBase64, isNotEmpty);
        expect(notice.payloadBase64, isNull);
        expect(jsonEncode(notice), isNot(contains('private')));
      }
      expect(pair.sender.xmppChats.chats, isEmpty);
      expect(pair.receiver.xmppChats.chats, isEmpty);
      expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
      final review = pair.receiver.reviewXmppCopy(pair.id)!;
      expect(review.outbound, isFalse);
      expect(review.account, 'receiver@xmpp.test');
      expect(review.service, 'upload.xmpp.test');
      expect(review.fileName, 'report.bin');
      review.cancel();
      expect(await pair.http.run(review.confirm), isFalse);
      expect(pair.http.gets, 0);
      expect(pair.requests, 0);
      expect(await pair.download(), isTrue);
      await pair.waitForDelivery();
      expect(pair.http.gets, 1);
      expect(pair.http.getUrl.toString(), read);
      expect(pair.http.getHeaders, isEmpty);
      expect(pair.http.closed, 2);
      expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
      expect(pair.relay.blobGets, 0);
    });

    for (final (count, size) in [
      (3, 2 * 131072 + 3),
      (32, ProviderDescriptor.maxBytes - 32 * 16),
    ]) {
      test(
        'a packed file uses one slot and one GET for all $count blocks',
        () async {
          final pair = _XmppCopyPair();
          final sealed = size + 16 * count;
          await pair.start(size: size, limit: sealed);
          expect(await pair.upload(), isTrue);
          expect(pair.network.uploads, hasLength(1));
          expect(pair.http.puts, 1);
          expect(pair.http.stored, hasLength(sealed));
          expect(pair.sender.canReviewXmppCopy(pair.id), isFalse);
          await pair.arrive();
          expect(pair.requests, 0);
          expect(pair.http.gets, 0);
          expect(pair.row.state.awaitsRecipientAck, isTrue);
          expect(await pair.download(), isTrue);
          await pair.waitForDelivery();
          expect(pair.requests, 0);
          expect(pair.http.gets, 1);
          expect(pair.http.getHeaders, isEmpty);
          expect(pair.http.closed, 2);
          expect(pair.relay.blobGets, 0);
        },
      );
    }

    test('a packed copy needs independent consent on both devices', () async {
      final pair = _XmppCopyPair();
      await pair.startCopy(true);
      final pending = pair.sender.reviewXmppCopy(pair.id)!;
      pending.cancel();
      expect(await pair.http.run(pending.confirm), isFalse);
      expect(pair.network.uploads, isEmpty);
      expect(pair.http.opened, 0);
      expect(await pair.upload(), isTrue);
      await pair.arrive();
      final offer = pair.receiver.reviewXmppCopy(pair.id)!;
      expect(offer.outbound, isFalse);
      offer.cancel();
      expect(await pair.http.run(offer.confirm), isFalse);
      expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
      expect(pair.http.gets, 0);
      // Choosing the ordinary download grants no access to the private URL.
      pair.relay.shouldFailStore = null;
      await pair.receiver.acceptIncomingAttachment(pair.id);
      await pair.waitForDelivery();
      expect(pair.http.gets, 0);
      expect(pair.http.puts, 1);
      expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
    });

    test(
      'a packed notice rejects a legacy downgrade and mixed positions',
      () async {
        final pair = _XmppCopyPair();
        await pair.startCopy(true);
        final sender = pair.sender.identity!;
        final recipient = pair.receiver.identity!.deviceId;
        final hash = base64Encode(Uint8List(32));
        final a = [0, hash, 'b' * 64];
        final b = [1, hash, 'c' * 64];
        final legacy = <String, dynamic>{
          'transfer': pair.id,
          'object': 'block0',
          'message': pair.row.id,
          'recipient': recipient,
          'length': pair.bytes.length + 16,
          'digest': 'a' * 64,
          'expiresAtMs': pair.now.millisecondsSinceEpoch + 600000,
          'url': 'https://upload.xmpp.test/get/opaque?key=private',
        };
        final packed = {
          ...legacy,
          'object': 'blocks',
          'length': pair.bytes.length + 32,
          'pieces': [a, b],
        };
        final crypto = CryptoService(identityProvider: () => sender);
        var index = 0;
        for (final fields in [
          {'retainedXmppV1': legacy},
          {'retainedXmppV1': packed},
          {'retainedXmppV2': legacy},
          {'retainedXmppV2': packed, 'retainedXmppV1': legacy},
          {'retainedXmppV2': packed, 'attachmentId': pair.id},
          for (final change in [
            {'object': 'block0'},
            {'length': pair.bytes.length + 16},
            {'recipient': sender.deviceId},
            {'message': 'wrong'},
            {'expiresAtMs': 0},
            {'url': 'https://unknown.example/slot'},
            {
              'pieces': [a],
            },
            {
              'pieces': [b, a],
            },
            {
              'pieces': [a, a],
            },
            {
              'pieces': [
                a,
                [1, hash, 'c' * 63],
              ],
            },
            {'additional': 'unexpected'},
          ])
            {
              'retainedXmppV2': {...packed, ...change},
            },
        ]) {
          final envelope = await crypto.encryptPayloadEnvelope(
            kind: 'attachment_blobs',
            messageId: 'packed-case-${index++}',
            conversationId: crypto.conversationIdFor(recipient),
            senderAccountId: sender.accountId,
            senderDeviceId: sender.deviceId,
            recipientDeviceId: recipient,
            contact: pair.sender.contacts.single,
            plaintext: jsonEncode(fields),
          );
          expect(await pair.receiver.processEnvelopesForTesting([envelope]), 1);
          expect(
            pair.receiver.canReviewXmppCopy(pair.id),
            isFalse,
            reason: 'Rejected notice $index',
          );
        }
        expect(pair.http.opened, 0);
        expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
        expect(await pair.upload(), isTrue);
        await pair.arrive();
        expect(pair.http.gets, 0);
      },
    );

    for (final offline in [false, true]) {
      test(
        'a corrupt packed tail falls back without a second GET (offline=$offline)',
        () async {
          final pair = _XmppCopyPair();
          await pair.startCopy(true);
          expect(await pair.upload(), isTrue);
          await pair.arrive();
          pair.http.stored!.last ^= 1;
          if (!offline) {
            pair.relay.shouldFailStore = (_, _, _, _, envelope) {
              if (envelope.kind == 'attachment_chunk_request') pair.requests++;
              return false;
            };
          }
          expect(await pair.download(), isTrue);
          await _waitForIroh(() => pair.http.closed == 2 && pair.requests > 0);
          expect(pair.receiver.attachmentAvailableLocally(pair.id), isFalse);
          expect(pair.row.state.awaitsRecipientAck, isTrue);
          expect(pair.http.gets, 1);
          if (offline) {
            await pair.receiver.pauseAttachment(pair.id);
            await pair.sender.pollNow();
            pair.relay.shouldFailStore = null;
            // Both missing positions can fail on the same relay. Its
            // second internet cooldown is one minute.
            pair.elapsed += const Duration(seconds: 61);
            await pair.receiver.resumeAttachment(pair.id);
          }
          await pair.waitForDelivery();
          expect(pair.http.gets, 1);
          expect(pair.http.puts, 1);
          expect(pair.relay.blobGets, 0);
        },
      );
    }

    for (final packed in [false, true]) {
      test(
        'a receiver outside the trial keeps only the peer offer${packed ? ' for a packed copy' : ''}',
        () async {
          final pair = _XmppCopyPair();
          await pair.startCopy(packed, receiverEnabled: false);
          expect(await pair.upload(), isTrue);
          await pair.receiver.pollNow();
          expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
          expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
          pair.relay.shouldFailStore = null;
          await pair.receiver.acceptIncomingAttachment(pair.id);
          await pair.waitForDelivery();
          expect(pair.http.gets, 0);
          expect(pair.relay.blobGets, 0);
        },
      );
    }

    for (final packed in [false, true]) {
      for (final event in ['expiry', 'rewind']) {
        test(
          'a ${packed ? 'packed' : 'single'} notice stays retired after $event',
          () async {
            final pair = _XmppCopyPair();
            await pair.startCopy(packed);
            expect(await pair.upload(), isTrue);
            await pair.arrive();
            final review = pair.receiver.reviewXmppCopy(pair.id)!;
            expect(review.available, isTrue);
            pair.elapsed = event == 'expiry'
                ? const Duration(minutes: 16)
                : const Duration(seconds: -30);
            expect(review.available, isFalse);
            pair.elapsed = Duration.zero;
            expect(review.available, isFalse);
            expect(await pair.http.run(review.confirm), isFalse);
            review.cancel();
            expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
            expect(pair.receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
            expect(pair.http.gets, 0);
          },
        );
      }

      for (final change in ['expiry', 'account change', 'policy withdrawal']) {
        test(
          'consent cannot revive a ${packed ? 'packed ' : ''}notice after $change',
          () async {
            final pair = _XmppCopyPair();
            await pair.startCopy(packed);
            expect(await pair.upload(), isTrue);
            await pair.arrive();
            final receiver = pair.receiver;
            final review = receiver.reviewXmppCopy(pair.id)!;
            if (change == 'expiry') {
              pair.elapsed += const Duration(minutes: 16);
            } else if (change == 'account change') {
              await receiver.disableXmppChats();
              await receiver.enableXmppChats();
            } else {
              final initial = receiver.identity!.connectivity;
              await receiver.updateGlobalConnectivity(
                initial.copyWith(
                  contentRefusals: initial.contentRefusals.withRefused(
                    TransportKind.xmpp,
                    ContentClass.fileSmall,
                    true,
                  ),
                ),
              );
              await receiver.updateGlobalConnectivity(initial);
            }
            expect(await pair.http.run(review.confirm), isFalse);
            review.cancel();
            expect(receiver.canReviewXmppCopy(pair.id), isFalse);
            expect(receiver.attachmentAwaitingAcceptance(pair.id), isTrue);
            expect(pair.http.gets, 0);
          },
        );
      }
    }

    for (final refusal in ['redirect', 'damaged ciphertext', 'peer offline']) {
      test('$refusal releases the slot to the ordinary peer', () async {
        final pair = _XmppCopyPair();
        await pair.start();
        expect(await pair.upload(), isTrue);
        await pair.arrive();
        if (refusal == 'redirect') {
          pair.http.getStatus = HttpStatus.temporaryRedirect;
        } else {
          pair.http.stored!.last ^= 1;
        }
        if (refusal != 'peer offline') {
          pair.relay.shouldFailStore = (_, _, _, _, envelope) {
            if (envelope.kind == 'attachment_chunk_request') pair.requests++;
            return false;
          };
        }
        expect(await pair.download(), isTrue);
        await _waitForIroh(() => pair.http.closed == 2 && pair.requests > 0);
        expect(pair.receiver.attachmentAvailableLocally(pair.id), isFalse);
        expect(pair.row.state.awaitsRecipientAck, isTrue);
        if (refusal == 'peer offline') {
          // Also lose the first peer request. A fresh route after the
          // cooldown must be able to finish without a second private GET.
          pair.relay.shouldFailStore = null;
          pair.elapsed += const Duration(seconds: 45);
          await pair.receiver.pauseAttachment(pair.id);
          await pair.sender.pollNow();
          await pair.receiver.resumeAttachment(pair.id);
        }
        await pair.waitForDelivery();
        expect(pair.http.gets, 1);
        expect(pair.relay.blobGets, 0);
      });
    }

    for (final packed in [false, true]) {
      test(
        'pausing a pending download discards late private bytes${packed ? ' for a packed copy' : ''}',
        () async {
          final pair = _XmppCopyPair();
          await pair.startCopy(packed);
          expect(await pair.upload(), isTrue);
          await pair.arrive();
          final wait = pair.http.waitAfterGet = Completer<void>();
          expect(await pair.download(), isTrue);
          await pair.http.reading.future.timeout(const Duration(seconds: 5));
          await pair.receiver.pauseAttachment(pair.id);
          expect(pair.http.closed, 2);
          wait.complete();
          await Future<void>.delayed(Duration.zero);
          expect(pair.receiver.attachmentAvailableLocally(pair.id), isFalse);
          expect(pair.row.state.awaitsRecipientAck, isTrue);
          pair.relay.shouldFailStore = null;
          await pair.receiver.resumeAttachment(pair.id);
          await pair.waitForDelivery();
          expect(pair.http.gets, 1);
        },
      );

      test(
        'an interrupted PUT never publishes or repeats after restart${packed ? ' for a packed copy' : ''}',
        () async {
          final pair = _XmppCopyPair();
          final wait = pair.http.waitAfterPut = Completer<void>();
          await pair.startCopy(packed);
          final pending = pair.upload();
          await pair.http.submitted.future.timeout(const Duration(seconds: 5));
          await pair.sender.pauseAttachment(pair.id);
          expect(await pending.timeout(const Duration(seconds: 1)), isFalse);
          wait.complete();
          await pair.sender.resumeAttachment(pair.id);
          await pair.receiver.pollNow();
          expect(pair.http.puts, 1);
          expect(pair.http.closed, 1);
          expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
          expect(pair.sender.canReviewXmppCopy(pair.id), isFalse);
          expect(pair.row.state.awaitsRecipientAck, isTrue);
          expect(
            pair.relay.storedEnvelopes.where(
              (e) => e.kind == 'attachment_blobs',
            ),
            isEmpty,
          );
          await pair.sender.flushPendingChanges();
          await pair.sender.initialize(requireUnlock: true);
          await pair.sender.resumeAttachment(pair.id);
          await _waitForIroh(
            () =>
                pair.sender.xmppChannel?.state == XmppCarrierState.connected &&
                pair.sender.xmppChatClient?.canSendFiles == true,
            reason: 'Fresh account did not finish service discovery',
          );
          // Reopening reconstructs the transfer and resets transient attempts.
          // Only durable vault evidence still prevents a second submission.
          expect(await pair.upload(), isFalse);
          expect(pair.http.puts, 1);
          expect(pair.network.uploads, hasLength(1));
          expect(pair.sender.canReviewXmppCopy(pair.id), isFalse);
          expect(pair.row.state.awaitsRecipientAck, isTrue);
        },
      );
    }

    for (final sent in [true, false]) {
      test('a late XMPP PUT never publishes a URL, sent=$sent', () async {
        final pair = _XmppCopyPair();
        await pair.start();
        final gate = Completer<void>();
        if (sent) {
          pair.http.waitAfterPut = gate;
        } else {
          pair.http.waitBeforePut = gate;
        }
        final pending = pair.upload();
        try {
          await (sent ? pair.http.submitted : pair.http.opening).future.timeout(
            const Duration(seconds: 5),
          );
          pair.elapsed += const Duration(seconds: 60);
        } finally {
          gate.complete();
        }
        expect(await pending, isFalse);
        expect(pair.http.puts, sent ? 1 : 0);
        expect(pair.http.closed, 1);
        expect(pair.sender.canReviewXmppCopy(pair.id), isFalse);
        await pair.receiver.pollNow();
        expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
        expect(
          pair.relay.storedEnvelopes.where((e) => e.kind == 'attachment_blobs'),
          isEmpty,
        );
        expect(pair.row.state.awaitsRecipientAck, isTrue);
      });
    }

    for (final denied in [
      'disabled',
      'wrong account',
      'missing limit',
      'below sealed length',
      'packed copy above the service limit',
    ]) {
      test('$denied cannot start a retained handoff', () async {
        final pair = _XmppCopyPair();
        await pair.start(
          enabled: denied != 'disabled',
          differentLogin: denied == 'wrong account',
          size: denied.startsWith('packed') ? 131073 : 71023,
          limit: switch (denied) {
            'missing limit' => null,
            'below sealed length' => 71038,
            'packed copy above the service limit' => 131073 + 31,
            _ => 999999,
          },
        );
        expect(pair.sender.reviewXmppCopy(pair.id), isNull);
        expect(pair.network.uploads, isEmpty);
        expect(pair.row.state.awaitsRecipientAck, isTrue);
      });
    }

    test('cancel before confirmation leaves both accounts alone', () async {
      final pair = _XmppCopyPair();
      await pair.start();
      final action = pair.sender.reviewXmppCopy(pair.id)!;
      expect(pair.sender.reviewXmppCopy(pair.id), isNull);
      action.cancel();
      expect(await pair.http.run(action.confirm), isFalse);
      expect(pair.sender.canReviewXmppCopy(pair.id), isTrue);
      expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
      expect(pair.network.uploads, isEmpty);
      expect(pair.http.opened, 0);
    });

    for (final put in [true, false]) {
      test(
        'unapproved ${put ? 'PUT' : 'GET'} origin blocks the upload',
        () async {
          final pair = _XmppCopyPair();
          if (put) {
            pair.network.providerPutUrl = 'https://other.test/put';
          } else {
            pair.network.providerGetUrl = 'https://other.test/get';
          }
          await pair.start();
          expect(await pair.upload(), isFalse);
          expect(pair.network.uploads, hasLength(1));
          expect(pair.http.opened, 0);
          expect(pair.row.state.awaitsRecipientAck, isTrue);
        },
      );
    }

    test(
      'a dropped XMPP connection releases the peer before a late GET',
      () async {
        final pair = _XmppCopyPair();
        await pair.startCopy(true);
        expect(await pair.upload(), isTrue);
        await pair.arrive();
        final gate = pair.http.waitAfterGet = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        expect(await pair.download(), isTrue);
        await pair.http.reading.future.timeout(const Duration(seconds: 5));
        pair.relay.shouldFailStore = (_, _, _, _, envelope) {
          if (envelope.kind == 'attachment_chunk_request') pair.requests++;
          return false;
        };
        await pair.receiver.xmppChannel!.session!.stop();
        await _waitForIroh(() => pair.http.closed == 2 && pair.requests > 0);
        await pair.waitForDelivery();
        expect(gate.isCompleted, isFalse);
        gate.complete();
        await Future<void>.delayed(Duration.zero);
        expect(pair.http.gets, 1);
        expect(pair.http.puts, 1);
        expect(pair.receiver.attachmentBytesFor(pair.id), pair.bytes);
        expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
      },
    );

    for (final connection in ['carrier', 'chat']) {
      for (final action in ['review', 'PUT', 'GET']) {
        test('$connection interruption retires a packed $action', () async {
          final pair = _XmppCopyPair();
          await pair.startCopy(true);
          final sending = action == 'PUT';
          final owner = sending ? pair.sender : pair.receiver;
          final gate = Completer<void>();
          addTearDown(() {
            if (!gate.isCompleted) gate.complete();
          });
          Future<bool>? submission;
          if (sending) {
            pair.http.waitAfterPut = gate;
            submission = pair.upload();
            await pair.http.submitted.future.timeout(
              const Duration(seconds: 5),
            );
          } else {
            expect(await pair.upload(), isTrue);
            await pair.arrive();
          }
          final review = action == 'review'
              ? owner.reviewXmppCopy(pair.id)!
              : null;
          if (action == 'GET') {
            pair.http.waitAfterGet = gate;
            expect(await pair.download(), isTrue);
            await pair.http.reading.future.timeout(const Duration(seconds: 5));
          }

          // Keep the HTTP response blocked. Reconnect the same account and
          // resource without going through sign-out or a settings change.
          final session = connection == 'carrier'
              ? owner.xmppChannel!.session!
              : owner.xmppChatClient!.session;
          await session.stop();
          await Future<void>.delayed(Duration.zero);
          final closed = pair.http.closed;
          session.start();
          await _waitForIroh(
            () =>
                owner.xmppChannel?.state == XmppCarrierState.connected &&
                owner.xmppChatClient?.canSendFiles == true,
            reason: 'The current account did not reconnect',
          );
          gate.complete();
          if (submission != null) {
            expect(await submission, isFalse);
            await pair.receiver.pollNow();
            expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
          }
          if (review != null) {
            expect(review.available, isFalse);
            expect(await pair.http.run(review.confirm), isFalse);
            expect(owner.canReviewXmppCopy(pair.id), isFalse);
          }
          expect(closed, action == 'GET' ? 2 : 1);
          expect(pair.http.puts, 1);
          expect(pair.http.gets, action == 'GET' ? 1 : 0);
          expect(pair.receiver.attachmentAvailableLocally(pair.id), isFalse);
          expect(pair.row.state.awaitsRecipientAck, isTrue);
        });
      }
    }

    for (final direction in ['review', 'PUT', 'GET']) {
      test('a saver transition retires a pending $direction', () async {
        final pair = _XmppCopyPair();
        const plugged = PowerState(charging: true, hasBattery: true);
        final power = _MutablePower(plugged);
        final energy = EnergyPolicy(source: power, isPhone: false);
        await energy.refresh(force: true);
        await pair.start(
          senderEnergy: direction == 'GET' ? null : energy,
          receiverEnergy: direction == 'GET' ? energy : null,
        );
        final gate = Completer<void>();
        Future<bool>? sending;
        final review = direction == 'review'
            ? pair.sender.reviewXmppCopy(pair.id)!
            : null;
        if (direction == 'GET') {
          expect(await pair.upload(), isTrue);
          await pair.arrive();
          pair.http.waitAfterGet = gate;
          expect(await pair.download(), isTrue);
          await pair.http.reading.future.timeout(const Duration(seconds: 5));
        } else if (direction == 'PUT') {
          pair.http.waitBeforePut = gate;
          sending = pair.upload();
          await pair.http.opening.future.timeout(const Duration(seconds: 5));
        }
        power.state = const PowerState(
          charging: true,
          hasBattery: true,
          batterySaver: true,
        );
        await energy.refresh(force: true);
        expect(energy.modeFor(NetworkCostClass.unmetered), EnergyMode.saver);
        power.state = plugged;
        await energy.refresh(force: true);
        expect(
          energy.modeFor(NetworkCostClass.unmetered),
          EnergyMode.unconstrained,
        );
        // A PUT closes via its cancellation future. Drain that callback
        // without allowing the delayed HTTP operation to finish first.
        await Future<void>.delayed(Duration.zero);
        final closed = pair.http.closed;
        gate.complete();
        if (review != null) {
          expect(review.available, isFalse);
          expect(await pair.http.run(review.confirm), isFalse);
          expect(pair.network.uploads, isEmpty);
        }
        if (sending != null) {
          expect(await sending, isFalse);
          expect(pair.http.puts, 0);
        }
        await Future<void>.delayed(Duration.zero);
        expect(
          closed,
          direction == 'GET'
              ? 2
              : direction == 'PUT'
              ? 1
              : 0,
        );
        expect(pair.receiver.attachmentAvailableLocally(pair.id), isFalse);
        expect(pair.row.state.awaitsRecipientAck, isTrue);
      });
    }

    for (final change in ['pause', 'sign out', 'policy']) {
      test('$change retires a pending PUT before any bytes leave', () async {
        final pair = _XmppCopyPair();
        final wait = pair.http.waitBeforePut = Completer<void>();
        await pair.start();
        final pending = pair.upload();
        await pair.http.opening.future.timeout(const Duration(seconds: 5));
        final sender = pair.sender;
        if (change == 'pause') {
          await sender.pauseAttachment(pair.id);
          await sender.resumeAttachment(pair.id);
        } else if (change == 'sign out') {
          await sender.disableXmppChats();
          await sender.enableXmppChats();
        } else {
          final initial = sender.identity!.connectivity;
          await sender.updateGlobalConnectivity(
            initial.copyWith(
              contentRefusals: initial.contentRefusals.withRefused(
                TransportKind.xmpp,
                ContentClass.fileSmall,
                true,
              ),
            ),
          );
          await sender.updateGlobalConnectivity(initial);
        }
        expect(await pending.timeout(const Duration(seconds: 1)), isFalse);
        wait.complete();
        await Future<void>.delayed(Duration.zero);
        expect(pair.http.closed, 1);
        expect(pair.http.puts, 0);
        expect(sender.canReviewXmppCopy(pair.id), isFalse);
        expect(pair.receiver.canReviewXmppCopy(pair.id), isFalse);
      });
    }
  });

  Future<({String id, MessengerController sender})> startReplicatedUpload(
    _IndependentRelays relay, {
    _MemoryVaultStore? vault,
  }) async {
    final delay = MessengerController.blobLeaveDelay;
    MessengerController.blobLeaveDelay = const Duration(minutes: 2);
    addTearDown(() => MessengerController.blobLeaveDelay = delay);
    Future<MessengerController> make(String name) async {
      final controller = await _createController(
        relayClient: relay,
        displayName: name,
        internetRelayHost: 'tcp://relay.example',
        vaultStore: name == 'Sender' ? vault : null,
        lanAddresses: const [],
        energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
      );
      addTearDown(controller.dispose);
      return controller;
    }

    final sender = await make('Sender');
    final receiver = await make('Receiver');
    await _pairControllers(sender, receiver);
    for (final host in ['second.test', 'third.test']) {
      await sender.addRelay(host: 'tcp://$host', port: defaultRelayPort);
    }
    for (final endpoint in sender.identity!.configuredRelays) {
      await sender.registerWithRelay(endpoint);
    }
    await _waitForIroh(() {
      unawaited(sender.pollNow());
      unawaited(receiver.pollNow());
      return sender.contacts.single.featureCapabilities.contains(
        ApplicationCapability.relayBlobAttachmentsV1,
      );
    });
    await sender.sendAttachment(
      contact: sender.contacts.single,
      bytes: Uint8List(400 * 1024),
      fileName: 'standby.bin',
    );
    final id = sender
        .messagesFor(receiver.identity!.deviceId)
        .singleWhere((m) => m.hasAttachment)
        .attachment!
        .id;
    return (id: id, sender: sender);
  }

  test(
    'two refused first blocks use a fresh server in the same turn',
    () async {
      final relay = _IndependentRelays();
      final (:sender, :id) = await startReplicatedUpload(relay);
      await sender.leaveBlobsForTesting(id);
      expect(sender.relayCopyAnnounced(id), isTrue);
      expect(
        relay.puts.take(2),
        unorderedEquals(['relay.example', 'second.test']),
      );
      expect(relay.puts.skip(2), List.filled(4, 'third.test'));
      expect(relay.firstBlocks, hasLength(3));
      expect(relay.firstBlocks, everyElement(same(relay.firstBlocks.first)));
    },
  );

  for (final restored in [false, true]) {
    test(
      'replaced relay copies await terminal cleanup restored=$restored',
      () async {
        final relay = _IndependentRelays()
          ..acceptInitialPair = true
          ..blobExpiryMs = DateTime.now()
              .add(const Duration(hours: 1))
              .millisecondsSinceEpoch;
        final vault = _MemoryVaultStore();
        final (:sender, :id) = await startReplicatedUpload(relay, vault: vault);
        await sender.leaveBlobsForTesting(id);
        expect(sender.relayCopyAnnounced(id), isTrue);
        expect(relay.puts, hasLength(8));
        sender.forgetLeftBlobsForTesting();
        // The first registration pair is now read-only. The fake's HAS
        // reply is empty, so the third server must accept every block.
        relay.acceptInitialPair = false;
        await sender.leaveBlobsForTesting(id);
        expect(sender.relayCopyAnnounced(id), isTrue);
        expect(relay.puts.skip(10), List.filled(4, 'third.test'));
        expect(relay.blobDeletes, isEmpty);
        final offer =
            (await vault.load()).transferSessions.single.relayBlobOffer!;
        expect(offer['relays'], hasLength(1));
        expect(offer['replacedCopies'], hasLength(2));
        if (restored) sender.forgetLeftBlobsForTesting();
        await sender.cancelTransfer(id);
        await _waitForIroh(() => relay.blobDeleteBatches.length >= 3);
        expect(relay.blobDeleteBatches, [4, 4, 4]);
      },
    );
  }

  test('blob refusals pause all aliases of one authenticated server', () async {
    var now = DateTime.utc(2026, 12, 29);
    final relay = _FakeRelayClient();
    final scored = scoringRelayClientForTesting(relay, () => now);
    final bytes = Uint8List(20);
    final hash = blobHashOf(bytes);
    Future<bool> put(String pin) => scored.client.putBlob(
      host: 'first.test',
      port: 7667,
      bytes: bytes,
      hash: hash,
      secret: 'read',
      expectedIdentityPublicKeyBase64: pin,
    );
    Future<Uint8List> read() => scored.client.getBlob(
      host: 'second.test',
      port: 8088,
      size: bytes.length,
      hash: hash,
      secret: 'read',
      expectedIdentityPublicKeyBase64: 'one',
    );
    relay.afterBlobPut = () async => throw StateError('rate limit exceeded');
    await expectLater(put('one'), throwsStateError);
    final until = scored.pausedUntil('second.test', 8088, 'one');
    expect(until, isNotNull);
    relay.afterBlobPut = null;
    await expectLater(put('one'), throwsStateError);
    await expectLater(read(), throwsStateError);
    await expectLater(
      scored.client.hasBlobs(
        host: 'second.test',
        port: 8088,
        hashes: [hash],
        secret: 'read',
        expectedIdentityPublicKeyBase64: 'one',
      ),
      throwsStateError,
    );
    await expectLater(
      scored.client.deleteBlobs(
        host: 'second.test',
        port: 8088,
        hashes: [hash],
        expectedIdentityPublicKeyBase64: 'one',
      ),
      throwsStateError,
    );
    expect(relay.blobDeletes, isEmpty);
    expect(relay.blobGets, 0);
    expect(relay.blobSecretsSeen, hasLength(1));
    expect(await put('two'), isTrue);
    expect(scored.pausedUntil('first.test', 7667, 'one'), until);
    now = until!;
    expect(await read(), bytes);
    expect(relay.blobGets, 1);
  });

  test(
    'a retired blob operation cannot pause the replacement profile',
    () async {
      var owner = Object();
      final relay = _FakeRelayClient();
      final scored = scoringRelayClientForTesting(
        relay,
        DateTime.now,
        owner: () => owner,
      );
      final bytes = Uint8List(24);
      Future<bool> put() => scored.client.putBlob(
        host: 'relay.test',
        port: 7667,
        bytes: bytes,
        hash: blobHashOf(bytes),
        secret: 'read',
        expectedIdentityPublicKeyBase64: 'one',
      );
      relay.afterBlobPut = () async {
        owner = Object();
        throw StateError('rate limit exceeded');
      };
      await expectLater(put(), throwsStateError);
      expect(scored.pausedUntil('relay.test', 7667, 'one'), isNull);
      relay.afterBlobPut = null;
      expect(await put(), isTrue);
    },
  );

  test(
    'a parked relay grant expiring during its reminder rearms upload',
    () async {
      var now = DateTime.now().toUtc();
      final relay =
          _FakeRelayClient(
              shouldBlackholeStore: (_, _, _, _, envelope) =>
                  envelope.kind == 'attachment_offer' ||
                  envelope.kind == 'attachment_blobs',
            )
            ..blobExpiryMs = now
                .add(const Duration(minutes: 2))
                .millisecondsSinceEpoch;
      Future<MessengerController> make(String name) async {
        final controller = await _createController(
          relayClient: relay,
          displayName: name,
          lanAddresses: const [],
          nowProvider: () => now,
          energyPolicy: EnergyPolicy.fixed(EnergyMode.unconstrained),
        );
        addTearDown(controller.dispose);
        return controller;
      }

      final sender = await make('Sender');
      final receiver = await make('Receiver');
      await _pairControllers(sender, receiver);
      await sender.registerWithRelay(sender.identity!.configuredRelays.first);
      await _waitForIroh(() {
        unawaited(sender.pollNow());
        unawaited(receiver.pollNow());
        return sender.contacts.single.featureCapabilities.contains(
          ApplicationCapability.relayBlobAttachmentsV1,
        );
      });
      sender.setAppForegroundState(false);
      await sender.sendAttachment(
        contact: sender.contacts.single,
        bytes: Uint8List(400 * 1024),
        fileName: 'expired-reminder.bin',
      );
      final id = sender
          .messagesFor(receiver.identity!.deviceId)
          .singleWhere((m) => m.hasAttachment)
          .attachment!
          .id;
      await _waitForIroh(
        () => sender.relayCopyAnnounced(id) && !sender.hasActiveTransfer,
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      relay.storeGateFor = (envelope) {
        if (envelope.kind != 'attachment_blobs') return null;
        if (!entered.isCompleted) entered.complete();
        return release.future;
      };
      var puts = 0;
      relay.afterBlobPut = () async {
        puts++;
      };
      sender.retryAttachment(id);
      await entered.future.timeout(const Duration(seconds: 5));
      now = now.add(const Duration(minutes: 3));
      expect(sender.relayCopyAnnounced(id), isFalse);
      expect(puts, 0);
      relay.blobExpiryMs = now
          .add(const Duration(hours: 1))
          .millisecondsSinceEpoch;
      release.complete();
      await _waitForIroh(
        () => sender.relayCopyAnnounced(id) && !sender.hasActiveTransfer,
        reason: 'expired reminder left the upload slot without a retry',
      );
      expect(puts, 4);
      expect(relay.blobDeletes, isEmpty);
    },
  );

  group('M53 retained provider controller', () {
    const source = BlockSource.retained('matrix');

    for (final lost in [false, true]) {
      final result = lost ? 'lost reply' : 'SMTP accepted';
      test(
        '$result survives restart and needs real recipient verification',
        () async {
          final f = _TrialTransfer();
          await f.start(outbox: true);
          final sender = f.sender;
          final smtp = _TrialOutbox(f)..loseReply = lost;
          final evidence = lost
              ? ProviderClaimState.uncertain
              : ProviderClaimState.accepted;
          expect(
            await smtp.send(),
            lost ? MailSubmission.uncertain : MailSubmission.accepted,
          );
          expect(smtp.issued, 1);
          expect(smtp.sealed, f.api.bytes);
          expect(smtp.row.state.awaitsRecipientAck, isTrue);
          expect(await smtp.status(), (
            submission: evidence,
            recipientConfirmed: false,
          ));
          expect(await smtp.send(), MailSubmission.uncertain);
          expect(smtp.encoded, 1);

          // A re-signed lifetime cannot repeat the same handoff or borrow
          // the original file's claim even when the bytes are identical.
          final renewal = _TrialOutbox(f, extend: 1000);
          expect(await renewal.send(), MailSubmission.uncertain);
          expect(renewal.encoded, 0);
          expect(await renewal.status(), (
            submission: ProviderClaimState.otherBinding,
            recipientConfirmed: false,
          ));
          expect(f.stage(), isNotNull);
          await f.receiver.acceptIncomingAttachment(f.id);
          await smtp.waitForDelivery(
            'Missing authenticated file completion after $result',
          );
          expect(f.receiver.attachmentBytesFor(f.id), f.bytes);
          expect(await smtp.status(), (
            submission: evidence,
            recipientConfirmed: true,
          ));
          await sender.flushPendingChanges();
          await sender.initialize(requireUnlock: true);
          final reopened = _TrialOutbox(f);
          expect(await reopened.status(), (
            submission: evidence,
            recipientConfirmed: true,
          ));
          expect((await renewal.status())?.recipientConfirmed, isFalse);
          expect(await reopened.send(), MailSubmission.skipped);
          expect(reopened.issued, 0);
        },
      );
    }

    test(
      'current consent, account, file and sealed bytes are independent',
      () async {
        final f = _TrialTransfer();
        await f.start(outbox: true);
        final smtp = _TrialOutbox(f);
        expect(await smtp.send(id: 'another'), MailSubmission.skipped);
        smtp.incarnation = Object();
        expect(await smtp.send(), MailSubmission.skipped);
        smtp.incarnation = f.sender.emailChannel!;
        smtp.signed = false;
        expect(await smtp.send(), MailSubmission.skipped);
        smtp.signed = true;
        smtp.consent = false;
        expect(await smtp.send(), MailSubmission.skipped);
        expect(await smtp.status(), isNull);
        smtp.consent = true;
        final changed = _TrialOutbox(f, digest: 'c' * 64);
        expect(await changed.send(), MailSubmission.skipped);
        expect(changed.encoded, 0);
        expect(await smtp.status(), (
          submission: ProviderClaimState.available,
          recipientConfirmed: false,
        ));
        expect(smtp.issued, 0);
      },
    );

    test(
      'pause retires pacing and keeps uncertainty after reopening',
      () async {
        final f = _TrialTransfer();
        await f.start(outbox: true);
        final gate = Completer<void>();
        final smtp = _TrialOutbox(f)..pace = gate;
        final attempt = smtp.send();
        await smtp.waiting.future.timeout(const Duration(seconds: 5));
        await f.sender.pauseAttachment(f.id);
        expect(
          await attempt.timeout(const Duration(seconds: 1)),
          MailSubmission.uncertain,
        );
        gate.complete();
        await Future<void>.delayed(Duration.zero);
        expect(smtp.issued, 0);
        await f.sender.flushPendingChanges();
        await f.sender.initialize(requireUnlock: true);
        final reopened = _TrialOutbox(f);
        expect(await reopened.status(), (
          submission: ProviderClaimState.uncertain,
          recipientConfirmed: false,
        ));
        await f.sender.resumeAttachment(f.id);
        expect(await reopened.send(), MailSubmission.uncertain);
        expect(reopened.encoded, 0);
      },
    );

    test(
      'a restored contact policy cannot revive a staged cached read',
      () async {
        final f = _TrialTransfer();
        await f.start();
        expect(f.stage(), isNotNull);
        final initial = f.receiver.contacts.single.routing;
        await f.receiver.updateContactRoutingPreferences(
          f.senderId,
          initial.copyWith(
            contentRefusals: initial.contentRefusals.withRefused(
              TransportKind.matrix,
              ContentClass.fileSmall,
              true,
            ),
          ),
        );
        await f.receiver.updateContactRoutingPreferences(f.senderId, initial);
        await f.receiver.acceptIncomingAttachment(f.id);
        await _waitForIroh(
          () => f.requests > 0,
          reason: 'Missing peer fallback after contact refusal',
        );
        expect(f.admissions, 0);
        expect(f.receiver.attachmentAvailableLocally(f.id), isFalse);
      },
    );

    for (final change in ['global refusal', 'carrier detach']) {
      test('$change retires a paced SMTP command before its turn', () async {
        final f = _TrialTransfer();
        await f.start(outbox: true, trialMailbox: _TrialCarrierInbox.connect);
        final turn = Completer<void>();
        final smtp = _TrialOutbox(f)..pace = turn;
        final pending = smtp.send();
        await smtp.waiting.future.timeout(const Duration(seconds: 5));
        final sender = f.sender;
        const kind = TransportKind.deltaChat;
        if (change == 'global refusal') {
          final initial = sender.identity!.connectivity;
          await sender.updateGlobalConnectivity(
            initial.copyWith(
              contentRefusals: initial.contentRefusals.withRefused(
                kind,
                ContentClass.fileSmall,
                true,
              ),
            ),
          );
          await sender.updateGlobalConnectivity(initial);
        } else {
          await sender.unregisterCarrierTransport(kind);
        }
        expect(
          await pending.timeout(const Duration(seconds: 1)),
          MailSubmission.uncertain,
        );
        turn.complete();
        await Future<void>.delayed(Duration.zero);
        expect(smtp.issued, 0);
        expect(await smtp.status(), (
          submission: ProviderClaimState.uncertain,
          recipientConfirmed: false,
        ));
        expect(
          await smtp.send(),
          change == 'global refusal'
              ? MailSubmission.uncertain
              : MailSubmission.skipped,
        );
        expect(smtp.encoded, 1);
      });
    }

    test('a disabled vault does not admit a source', () async {
      final f = _TrialTransfer();
      await f.start(enabled: false);
      expect(f.stage(), isNull);
      expect(f.admissions, 0);
      expect(
        f.receiver.blockSourcesForTesting(f.id)!.contains(source),
        isFalse,
      );
    });

    test(
      'admission requires the signed direct offer and independent consent',
      () async {
        final f = _TrialTransfer();
        await f.start();
        expect(f.stage(from: 'unknown'), isNull);
        expect(f.stage(messageId: 'other'), isNull);
        f.signed = false;
        expect(f.stage(), isNull);
        f.signed = true;
        f.consent = false;
        expect(f.stage(), isNull);
        f.consent = true;
        final prefs = f.receiver.identity!.connectivity;
        await f.receiver.updateGlobalConnectivity(
          prefs.copyWith(
            contentRefusals: prefs.contentRefusals.withRefused(
              TransportKind.matrix,
              ContentClass.fileSmall,
              true,
            ),
          ),
        );
        expect(f.stage(), isNull);
        expect(f.admissions, 0);
        expect(f.receiver.attachmentAvailableLocally(f.id), isFalse);
      },
    );

    test(
      'an admitted provider rearms a transfer waiting for a peer route',
      () async {
        final f = _TrialTransfer();
        await f.start();
        const refused = ContentRefusals({
          TransportKind.lan: {ContentClass.fileSmall},
          TransportKind.iroh: {ContentClass.fileSmall},
          TransportKind.conestRelay: {ContentClass.fileSmall},
        });
        await f.receiver.updateGlobalConnectivity(
          f.receiver.identity!.connectivity.copyWith(contentRefusals: refused),
        );
        await f.receiver.acceptIncomingAttachment(f.id);
        await _waitForIroh(
          () =>
              f.receiver
                  .transferSnapshotFor(f.id)
                  ?.error
                  ?.contains('cannot arrive over the routes') ==
              true,
          reason: 'an unregistered bulk policy kept a carrier-only file awake',
        );
        Timer? rearmed;
        f.receiver.inboundRetryTimerForTesting = (delay, wake) =>
            rearmed = Timer(delay, wake);
        expect(f.stage(), isNotNull);
        expect(rearmed?.isActive, isTrue);
        await _waitForIroh(
          () => f.receiver.attachmentAvailableLocally(f.id),
          reason: 'the retained source failed to finish the waiting file',
        );
        expect(rearmed?.isActive, isFalse);
        expect(f.receiver.attachmentBytesFor(f.id), f.bytes);
        expect(f.requests, 0);
        expect(f.api.downloads, 1);
      },
    );

    test(
      'one selected object completes through the real inbound journal',
      () async {
        final f = _TrialTransfer();
        await f.start();
        final sources = f.receiver.blockSourcesForTesting(f.id)!;
        final stale = f.stage()!;
        final live = f.stage()!;
        stale();
        expect(f.admissions, 0);
        expect(f.receiver.attachmentAwaitingAcceptance(f.id), isTrue);
        await f.receiver.acceptIncomingAttachment(f.id);
        await _waitForIroh(() => f.receiver.attachmentAvailableLocally(f.id));
        live();
        expect(f.receiver.attachmentBytesFor(f.id), f.bytes);
        expect(sources.deliveredBy(source), 1);
        expect(sources.hasRequests, isFalse);
        expect(f.api.downloads, 1);
        expect(f.requests, 0);
        expect(f.stage(), isNull);
      },
    );

    test('LAN alone rearms a transfer with no registered bulk route', () async {
      final receiver = _InProcessLanDirectChannel(host: '192.168.3.8');
      final peer = _InProcessLanDirectChannel(host: '192.168.3.9');
      addTearDown(receiver.stop);
      addTearDown(peer.stop);
      final f = _TrialTransfer();
      await f.start(direct: receiver);
      const refused = ContentRefusals({
        TransportKind.iroh: {ContentClass.fileSmall},
        TransportKind.conestRelay: {ContentClass.fileSmall},
      });
      await f.receiver.updateGlobalConnectivity(
        f.receiver.identity!.connectivity.copyWith(contentRefusals: refused),
      );
      await f.receiver.acceptIncomingAttachment(f.id);
      await _waitForIroh(
        () =>
            f.receiver
                .transferSnapshotFor(f.id)
                ?.error
                ?.contains('cannot arrive over the routes') ==
            true,
      );
      final port = (await receiver.start())!;
      final remote = (await peer.start())!;
      var requests = 0;
      peer.onEnvelope = (envelope) async {
        if (envelope.kind != 'attachment_chunk_request') return;
        requests++;
        await peer.putAttachmentBlock(
          host: receiver.host,
          port: port,
          block: LanAttachmentBlock(
            attachmentId: f.id,
            index: 0,
            hash: Uint8List.fromList(hashes.sha256.convert(f.bytes).bytes),
            ciphertext: f.api.bytes,
          ),
        );
      };
      f.receiver.cachePeerLanDirectHintForTesting(f.senderId, {
        'senderLanDirectPort': remote,
        'senderLanAddresses': [peer.host],
        'senderLanBinaryVersion': 1,
      });
      await _waitForIroh(() => f.receiver.attachmentAvailableLocally(f.id));
      expect(f.receiver.attachmentBytesFor(f.id), f.bytes);
      expect(requests, 1);
      expect(receiver.acceptedBlocks, 1);
      expect(f.admissions, 0);
      expect(f.api.downloads, 1, reason: 'Only the initial cache fill');
      expect(f.requests, 0);
    });

    test('a new Wi-Fi endpoint preserves the active provider read', () async {
      final f = _TrialTransfer();
      await f.start();
      final sources = f.receiver.blockSourcesForTesting(f.id)!;
      expect(f.stage(), isNotNull);
      Object? before;
      Object? after;
      var active = 0;
      // The private cache is already populated. Inject the change during
      // authorization of this scheduler read, after it acquired its turn.
      f.onRead = () {
        before = sources.requestTurn(0, source);
        if (before == null) return;
        f.onRead = null;
        f.receiver.cachePeerLanDirectHintForTesting(f.senderId, {
          'senderLanDirectPort': 7531,
          'senderLanAddresses': ['192.168.3.8'],
          'senderLanBinaryVersion': 1,
        });
        after = sources.requestTurn(0, source);
        active = sources.inFlightOn(source);
      };
      await f.receiver.acceptIncomingAttachment(f.id);
      await _waitForIroh(() => before != null);
      expect(
        f.receiver.peerLanDirectEndpointForTesting(f.senderId)?.port,
        7531,
      );
      expect(after, same(before));
      expect(active, 1);
      await _waitForIroh(() => f.receiver.attachmentAvailableLocally(f.id));
      expect(f.receiver.attachmentBytesFor(f.id), f.bytes);
      expect(sources.deliveredBy(source), 1);
      expect(f.api.downloads, 1);
      expect(f.requests, 0);
    });

    for (final reason in ['cancel', 'bad block', 'consent', 'signature']) {
      test(
        '$reason releases the lease without a recipient completion',
        () async {
          final f = _TrialTransfer();
          await f.start(damage: reason == 'bad block');
          final sources = f.receiver.blockSourcesForTesting(f.id)!;
          final stop = f.stage()!;
          f.onRead = () {
            if (reason == 'cancel') stop();
            if (reason == 'consent') f.consent = false;
            if (reason == 'signature') f.signed = false;
          };
          await f.receiver.acceptIncomingAttachment(f.id);
          await _waitForIroh(
            () => f.requests > 0,
            reason:
                'No peer fallback after $reason retired the selected object',
          );
          expect(f.admissions, greaterThan(0));
          expect(sources.contains(source), isFalse);
          expect(sources.inFlightOn(source), 0);
          expect(sources.deliveredBy(source), 0);
          expect(f.receiver.attachmentTransferProgress(f.id), 0);
          expect(f.receiver.attachmentAvailableLocally(f.id), isFalse);
          expect(f.api.downloads, 1);
        },
      );
    }
  });
}

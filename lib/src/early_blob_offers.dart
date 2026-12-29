part of 'messenger_controller.dart';

/// Authenticated announcements may overtake the descriptor on another
/// route. Hold only bounded data in memory until the regular offer arrives.
class _EarlyBlobOffers {
  static const _lifetime = Duration(minutes: 2);
  // At most 240 ordinary 128 KiB blocks per file. Larger files have no
  // automatic relay path. Never keep raw peer JSON or a peer-supplied pin.
  static const _capacity = 32;
  final _held =
      <
        (String, String),
        ({
          DateTime expires,
          String account,
          String signingKey,
          String publicKey,
          String peerBinding,
          BlobAnnouncement announcement,
          Map<String, dynamic> bindings,
        })
      >{};
  Timer? _timer;

  void stage(
    MessengerController owner,
    ContactRecord sender,
    Map<String, dynamic> payload,
  ) {
    final hashes = payload['blobs'];
    final signing = sender.signingPublicKeyBase64;
    if (hashes is! List ||
        hashes.length >
            MessengerController.maxAttachmentSizeBytes ~/
                MessengerController._attachmentChunkSize ||
        signing == null ||
        signing.isEmpty ||
        sender.ownDevice ||
        !sender.canSendOutbound) {
      return;
    }
    final announcement = BlobAnnouncement.parse(payload, blocks: hashes.length);
    if (announcement == null) return;
    final pins = <PeerEndpoint, String>{};
    for (final relay in owner.identity!.configuredRelays) {
      final route = relay.routeKey;
      if (!announcement.relays.contains(route)) continue;
      final pin = owner._pinnedIdentityKeyForRoute(relay);
      if (pin != null && pin.isNotEmpty) pins[relay] = pin;
    }
    if (pins.isEmpty) return;
    final key = (sender.deviceId, announcement.attachmentId);
    _held.remove(key);
    if (_held.length >= _capacity) _held.remove(_held.keys.first);
    _held[key] = (
      expires: owner._now().add(_lifetime),
      account: sender.accountId,
      signingKey: signing,
      publicKey: sender.publicKeyBase64,
      peerBinding: owner._transferRecipientBinding(sender),
      announcement: announcement,
      bindings: announcement.localBindings(pins),
    );
    _arm(owner);
  }

  void _arm(MessengerController owner) {
    if (_held.isEmpty || _timer != null) return;
    final expires = _held.values.first.expires;
    _timer = Timer(expires.difference(owner._now()), () {
      _timer = null;
      // Even if the wall clock moved back, evict the timer's own cohort.
      final now = owner._now();
      _held.removeWhere(
        (_, entry) =>
            !entry.expires.isAfter(now) || !entry.expires.isAfter(expires),
      );
      _arm(owner);
    });
  }

  Map<String, dynamic>? take(
    MessengerController owner,
    ContactRecord sender,
    _InboundAttachmentState state,
  ) {
    final descriptor = state.descriptor;
    final entry = _held.remove((sender.deviceId, descriptor.id));
    if (entry == null) return null;
    if (_held.isEmpty) clear();
    final live = owner._contactByDeviceId(sender.deviceId);
    if (!entry.expires.isAfter(owner._now()) ||
        live == null ||
        live.ownDevice ||
        !live.canSendOutbound ||
        !sender.sameRecipientAs(live) ||
        entry.account != sender.accountId ||
        entry.account != live.accountId ||
        entry.signingKey != sender.signingPublicKeyBase64 ||
        entry.signingKey != live.signingPublicKeyBase64 ||
        entry.publicKey != sender.publicKeyBase64 ||
        entry.publicKey != live.publicKeyBase64 ||
        descriptor.chunkSize != MessengerController._attachmentChunkSize ||
        descriptor.effectiveChunkCount !=
            entry.announcement.blobHashes.length ||
        entry.announcement.readSecret !=
            deriveReadSecret(
              base64Decode(descriptor.encryptionKeyBase64),
              descriptor.id,
            )) {
      return null;
    }
    final saved = {
      ...entry.announcement.toJson(),
      ...entry.bindings,
      'peerSigningKey': entry.signingKey,
      'peerPublicKey': entry.publicKey,
      'peerBinding': entry.peerBinding,
    };
    return owner._attachRelaySources(live, state, saved, restoring: true)
        ? saved
        : null;
  }

  void discard(String peer, String id) {
    _held.remove((peer, id));
    if (_held.isEmpty) clear();
  }

  void clear() {
    _timer?.cancel();
    _timer = null;
    _held.clear();
  }
}

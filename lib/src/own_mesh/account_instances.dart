part of '../messenger_controller.dart';

/// The old one-account-per-network vault is already a catalogue of slots.
/// Project its keys without moving the encrypted settings or duplicating
/// account data. Client-only slots (for example xmppChats) are separate.
extension VaultCarrierInstances on VaultSnapshot {
  TransportInstanceKey? carrierInstance(TransportKind kind) {
    if (!kind.isCarrier) return null;
    final configured = kind == TransportKind.matrix
        ? matrixSession != null
        : carrierAccounts.containsKey(kind.name);
    return configured ? defaultTransportInstance(kind) : null;
  }

  /// Compare only locally. No addresses, credential material or hashes of
  /// credentials leave the vault, even when replacing a live session.
  int _retiredBindings(VaultSnapshot next) {
    final x = carrierAccounts[TransportKind.xmpp.name];
    final m = matrixSession;
    final e = carrierAccounts[TransportKind.deltaChat.name];
    final newX = next.carrierAccounts[TransportKind.xmpp.name];
    final newM = next.matrixSession;
    final newE = next.carrierAccounts[TransportKind.deltaChat.name];
    int mask(bool xmpp, bool matrix, bool email) =>
        (xmpp ? 1 : 0) | (matrix ? 2 : 0) | (email ? 4 : 0);
    return MeshOwner.retire(
      presence: mask(
        (x == null) != (newX == null),
        (m == null) != (newM == null),
        (e == null) != (newE == null),
      ),
      principal: mask(
        x?['jid'] != newX?['jid'],
        m?['userId'] != newM?['userId'],
        e?['mail'] != newE?['mail'],
      ),
      device: mask(
        x?['resource'] != newX?['resource'],
        m?['deviceId'] != newM?['deviceId'] || m?['store'] != newM?['store'],
        e?['mailboxKey'] != newE?['mailboxKey'],
      ),
      login: mask(
        x?['password'] != newX?['password'],
        m?['accessToken'] != newM?['accessToken'] ||
            m?['refreshToken'] != newM?['refreshToken'] ||
            m?['oauthClientId'] != newM?['oauthClientId'],
        e?['password'] != newE?['password'] ||
            e?['chatmail'] != newE?['chatmail'],
      ),
      server: mask(
        x?['endpoints'] != newX?['endpoints'],
        m?['homeserver'] != newM?['homeserver'],
        e?['imapHost'] != newE?['imapHost'] ||
            e?['imapPort'] != newE?['imapPort'] ||
            e?['smtpHost'] != newE?['smtpHost'] ||
            e?['smtpPort'] != newE?['smtpPort'],
      ),
      cursor: mask(
        false,
        matrixSyncToken != next.matrixSyncToken,
        e?['lastUid'] != newE?['lastUid'] ||
            e?['uidValidity'] != newE?['uidValidity'],
      ),
    );
  }

  /// Compare only fields that bind a running radio, relay or bot connection.
  /// A fresh vault decode gives lists and radio maps new object identities.
  ({int retire, int preferences}) _localBindings(VaultSnapshot next) {
    var presence = 0;
    var principal = 0;
    var endpoint = 0;
    var network = 0;
    var preferences = 0;
    var cursor = 0;
    for (final (kind, bit) in _localCarriers) {
      final before = carrierAccounts[kind.name];
      final after = next.carrierAccounts[kind.name];
      if (identical(before, after)) continue;
      if (before == null || after == null) {
        presence |= bit;
        continue;
      }
      bool changed(String field) => before[field] != after[field];
      if (kind == TransportKind.telegram) {
        final a = TelegramBotConfig.fromJson(before);
        final b = TelegramBotConfig.fromJson(after);
        if (a == null ||
            b == null ||
            a.botId != b.botId ||
            a.token != b.token) {
          principal |= bit;
        }
        if (a?.username != b?.username) endpoint |= bit;
        continue;
      }
      if (kind == TransportKind.discord) {
        final a = DiscordBotConfig.fromJson(before);
        final b = DiscordBotConfig.fromJson(after);
        if (a == null ||
            b == null ||
            a.botId != b.botId ||
            a.username != b.username ||
            a.token != b.token) {
          principal |= bit;
        }
        if (a?.channelId != b?.channelId) endpoint |= bit;
        continue;
      }
      if (kind == TransportKind.bitchat) {
        // This flat record also owns visibility, direct chat and gateway
        // settings. A restored hidden profile must never keep advertising.
        final a = BitchatCarrierConfig.fromJson(before);
        final b = BitchatCarrierConfig.fromJson(after);
        if (a == null || b == null || !mapEquals(a.toJson(), b.toJson())) {
          principal |= bit;
        }
        continue;
      }
      if (kind == TransportKind.tor) {
        final a = TorCarrierConfig.fromJson(before);
        final b = TorCarrierConfig.fromJson(after);
        if (a == null || b == null) {
          principal |= bit;
          continue;
        }
        if (a.address != b.address) principal |= bit;
        if (a.pluggableTransports != b.pluggableTransports ||
            !listEquals(a.bridges, b.bridges)) {
          network |= bit;
        }
        continue;
      }
      if (kind == TransportKind.nostr) {
        if (changed('secretKey')) principal |= bit;
        final a = before['relays'];
        final b = after['relays'];
        if (a is! List || b is! List || !listEquals(a, b)) network |= bit;
        if (changed('since')) cursor |= bit;
        continue;
      }
      if (changed('link') || changed('host') || changed('port')) {
        endpoint |= bit;
      }
      if (kind == TransportKind.reticulum) {
        if (changed('identityKey') || changed('nameHash')) principal |= bit;
        final a = before['radio'];
        final b = after['radio'];
        if (!identical(a, b) && (a is! Map || b is! Map || !mapEquals(a, b))) {
          network |= bit;
        }
      } else {
        if (changed(kind == TransportKind.meshCore ? 'publicKey' : 'nodeNum')) {
          principal |= bit;
        }
        if ((before['appMessages'] == true) != (after['appMessages'] == true)) {
          preferences |= bit;
        }
      }
    }
    return MeshOwner.localBindings(
      includeBots: true,
      presence: presence,
      principal: principal,
      endpoint: endpoint,
      network: network,
      preferences: preferences,
      cursor: cursor,
    );
  }

  /// A private lookup within this vault only. Device ids and resource
  /// changes do not buy a second allowance on the same server account.
  String? _carrierOwner(TransportKind kind) {
    final address = switch (kind) {
      TransportKind.xmpp => carrierAccounts[kind.name]?['jid'],
      TransportKind.deltaChat => carrierAccounts[kind.name]?['mail'],
      TransportKind.matrix => matrixSession?['userId'],
      _ => null,
    };
    if (address is! String || address.isEmpty || address.length > 1024) {
      return null;
    }
    return kind == TransportKind.matrix ? address : address.toLowerCase();
  }
}

const _localCarriers = [
  (TransportKind.meshCore, 1),
  (TransportKind.meshtastic, 2),
  (TransportKind.reticulum, 4),
  (TransportKind.nostr, 8),
  (TransportKind.bitchat, 16),
  (TransportKind.tor, 32),
  (TransportKind.telegram, 64),
  (TransportKind.discord, 128),
];

/// One book per local installation. A registration is short-lived, but a
/// provider's wait applies after the same account reconnects. Only opaque,
/// local slot keys reach the limiter. No address goes in a route identifier.
final class _CarrierBudgets {
  // The ordinary mailbox window also covers an hour of prior Chatmail
  // traffic when this address is restored with a different server.
  static final _mailHistory = NetworkBudgets.email();
  // XMPP, Matrix, mail and both bot networks can retain a bounded history.
  // Keep room for one default slot per kind, including unconfigured adapters.
  final _book = LimiterBook(
    maxLimiters: MeshOwner.capacity * 5 + TransportKind.values.length,
  );
  final _managed = Expando<bool>();
  final _recent = <TransportInstanceKey, Map<String, String>>{};
  int _next = 0;

  // Recycle idle entries within this network so changing accounts cannot
  // evict another network's active adapter.
  int _slot(Map<String, String> keys, bool sameOwner) {
    var outstanding = 0;
    var waiting = 0;
    var spent = 0;
    var throttled = 0;
    // The usual reconnect is constant time. Only a new account hitting
    // this network's limit needs to inspect the bounded history.
    if (!sameOwner && keys.length == MeshOwner.capacity) {
      var bit = 1;
      for (final id in keys.values) {
        final limiter = _book.peek(id);
        if (limiter != null) {
          if (limiter.hasOutstandingTurns) outstanding |= bit;
          if (limiter.isResting) waiting |= bit;
          if (!limiter.burstIsFull || limiter.hasQuotaDebt) spent |= bit;
          if (limiter.isThrottled) throttled |= bit;
        }
        bit <<= 1;
      }
    }
    return MeshOwner.budget(
      occupied: keys.length,
      sameOwner: sameOwner,
      outstanding: outstanding,
      waiting: waiting,
      spent: spent,
      throttled: throttled,
    );
  }

  String? _key(VaultSnapshot snapshot, TransportKind kind, bool create) {
    final instance = snapshot.carrierInstance(kind);
    // Bot account waits span token rotations, renames and channel moves.
    // A bot ID is a private budget key only, never a private holder grant.
    final owner = switch (kind) {
      TransportKind.telegram => TelegramBotConfig.fromJson(
        snapshot.carrierAccounts[kind.name],
      )?.botId.toString(),
      TransportKind.discord => DiscordBotConfig.fromJson(
        snapshot.carrierAccounts[kind.name],
      )?.botId,
      _ => snapshot._carrierOwner(kind),
    };
    if (instance == null || owner == null) {
      return defaultTransportInstance(kind).$2;
    }
    if (!create) return _recent[instance]?[owner];
    final keys = _recent[instance] ??= {};
    final known = keys[owner];
    final slot = _slot(keys, known != null);
    if (slot == MeshOwner.refused) {
      throw const LimiterRefused(LimiterRefusal.queueFull);
    }
    if (slot == MeshOwner.reuse) {
      keys.remove(owner);
      return keys[owner] = known!;
    }
    if (slot >= MeshOwner.retireBase) {
      final idle = keys.entries.elementAt(slot - MeshOwner.retireBase);
      keys.remove(idle.key);
      _book.remove(idle.value);
    }
    return keys[owner] = '${instance.$2}/${++_next}';
  }

  bool owns(NetworkLimiter turns) => _managed[turns] == true;

  NetworkLimiter bind(
    VaultSnapshot snapshot,
    TransportKind kind,
    LimiterBudget policy,
  ) {
    final mailQuota =
        kind == TransportKind.deltaChat &&
        policy.quota != null &&
        policy.gap > Duration.zero;
    final turns = _book.forAccount(
      _key(snapshot, kind, true)!,
      policy,
      retainFor: mailQuota ? _mailHistory : null,
    );
    _managed[turns] = true;
    return turns;
  }

  NetworkLimiter? peek(VaultSnapshot snapshot, TransportKind kind) {
    final key = _key(snapshot, kind, false);
    return key == null ? null : _book.peek(key);
  }

  void close() {
    _recent.clear();
    _book.close();
  }
}

// Weak keys cannot extend the lifetime of a retired transport or vault.
final _retainedCarrierGeneration = Expando<Object>();

extension _PrivateCarrierInstances on MessengerController {
  /// A same-profile restore can retain a channel. Admit its callbacks only
  /// after the exact restore which approved that channel has completed.
  bool _retainedCarrierCurrent(Object channel) {
    final generation = appModeOwner;
    if (generation == null ||
        _contactApprovalOwner == null ||
        !identical(generation, _openedVaultGeneration) ||
        !identical(generation, _retainedCarrierGeneration[channel])) {
      return false;
    }
    return _carrierSessionCurrent(channel);
  }

  /// A pending save can change the login or server before the adapter is
  /// replaced. Use the same live binding for callbacks and queued sends.
  bool _carrierSessionCurrent(Object channel, {String? mailbox}) {
    if (channel is XmppCarrierChannel) {
      const kind = TransportKind.xmpp;
      final config = _snapshot.carrierAccounts[kind.name];
      final session = channel.config;
      return identical(channel, _xmppChannel) &&
          identical(channel, _carrierTransports[kind]?.channel) &&
          MeshOwner.sessionCurrent(
            SessionCarrier.xmpp,
            samePrincipal: session.jid == _snapshot._carrierOwner(kind),
            sameDevice: session.resource == config?['resource'],
            sameLogin: session.password == config?['password'],
            // The account's domain is part of the JID. Discovered endpoints
            // are reconnect hints, independent of the authenticated session.
            sameServer: true,
          );
    }
    if (channel is EmailCarrierChannel) {
      const kind = TransportKind.deltaChat;
      final config = _snapshot.carrierAccounts[kind.name];
      final session = channel.config;
      return identical(channel, _emailChannel) &&
          identical(channel, _carrierTransports[kind]?.channel) &&
          MeshOwner.sessionCurrent(
            SessionCarrier.email,
            samePrincipal: session.mail == config?['mail'],
            sameDevice:
                (mailbox ?? base64Url.encode(session.mailboxKey)) ==
                config?['mailboxKey'],
            sameLogin:
                session.password == config?['password'] &&
                session.chatmail == (config?['chatmail'] == true),
            sameServer:
                session.imapHost == config?['imapHost'] &&
                session.imapPort == config?['imapPort'] &&
                session.smtpHost == config?['smtpHost'] &&
                session.smtpPort == config?['smtpPort'],
          );
    }
    return false;
  }

  /// Stops are reversible. A replaced installation must also relinquish
  /// the account references that ordinary "resume" would otherwise reopen.
  /// Remove every binding and listener synchronously, then drain only the
  /// objects captured here. A later owner can never be detached by this job.
  ///
  /// During a same-profile reload keep the existing connections unless the
  /// vault really selected a different account. Cursor and endpoint writes
  /// leave a running connection and its server wait alone.
  Future<void>? _retireCarrierBindings({VaultSnapshot? retaining}) {
    final replace = retaining == null;
    final retireMask = replace ? 7 : _snapshot._retiredBindings(retaining);
    final changes = <TransportKind>{};
    if (replace) {
      changes.addAll(_carrierTransports.keys);
      changes.addAll(_carrierInboundSubscriptions.keys);
      changes.addAll(_carrierReceiptSubscriptions.keys);
      _carrierRegistrationTurns.clear();
      _carrierKeys.clear();
      _carrierRefreshAskedAt.clear();
      _carrierRefreshAskedDigest.clear();
    } else {
      final local = _snapshot._localBindings(retaining);
      for (final (kind, bit) in _localCarriers) {
        if (local.retire & bit != 0) changes.add(kind);
      }
      if (local.preferences & 1 != 0) {
        _meshCoreChannel?.appMessages =
            retaining.carrierAccounts[TransportKind
                .meshCore
                .name]?['appMessages'] ==
            true;
      }
      if (local.preferences & 2 != 0) {
        _meshtasticChannel?.appMessages =
            retaining.carrierAccounts[TransportKind
                .meshtastic
                .name]?['appMessages'] ==
            true;
      }
      if (retireMask & 1 != 0) changes.add(TransportKind.xmpp);
      if (retireMask & 4 != 0) changes.add(TransportKind.deltaChat);
      final xmpp = _xmppChannel;
      final email = _emailChannel;
      if (xmpp != null && !changes.contains(TransportKind.xmpp)) {
        _retainedCarrierGeneration[xmpp] = _contactApprovalGeneration;
      }
      if (email != null && !changes.contains(TransportKind.deltaChat)) {
        _retainedCarrierGeneration[email] = _contactApprovalGeneration;
      }
    }

    if (replace || changes.contains(TransportKind.discord)) {
      _discordChannel = null;
    }
    if (replace || changes.contains(TransportKind.telegram)) {
      _telegramChannel = null;
    }
    if (replace || changes.contains(TransportKind.tor)) {
      _torChannel = null;
      _loggedTorError = null;
    }
    Future<void>? bluetooth;
    if (replace || changes.contains(TransportKind.bitchat)) {
      _bitchatInboxTimer?.cancel();
      _bitchatInboxTimer = null;
      bluetooth = _closeBitchatIdentity();
      _bitchatChannel = null;
    }
    if (replace || changes.contains(TransportKind.meshCore)) {
      _meshCoreChannel = null;
    }
    if (replace || changes.contains(TransportKind.meshtastic)) {
      _meshtasticChannel = null;
    }
    if (replace || changes.contains(TransportKind.nostr)) _nostrChannel = null;
    if (replace || changes.contains(TransportKind.reticulum)) {
      _reticulumChannel = null;
    }

    final registry = _transportRegistry;
    void retire(TransportAdapter adapter) {
      final key = defaultTransportInstance(adapter.kind);
      final registration = registry?.registrationFor(key);
      if (registration != null) {
        registry!.unregisterBinding(registration, adapter);
      }
    }

    final subscriptions = <StreamSubscription<dynamic>>[];
    final retired = <CarrierTransportAdapter>[];
    for (final kind in changes) {
      _carrierRegistrationTurns.remove(kind);
      final adapter = _carrierTransports.remove(kind);
      if (adapter != null) {
        retire(adapter);
        retired.add(adapter);
      }
      subscriptions.addAll([
        ?_carrierInboundSubscriptions.remove(kind),
        ?_carrierReceiptSubscriptions.remove(kind),
      ]);
    }
    if (replace || changes.contains(TransportKind.xmpp)) {
      _xmppChannel = null;
      _xmppCarrierSettingsTurn = Object();
    }
    if (replace || changes.contains(TransportKind.deltaChat)) {
      _emailChannel = null;
      _emailEdit = null;
    }
    final matrix = _matrixTransport;
    if (matrix != null && retireMask & 2 != 0) {
      retire(matrix);
      _matrixTransport = null;
      final client = _matrixClient;
      _matrixClient = null;
      final inbound = _matrixInboundSubscription;
      _matrixInboundSubscription = null;
      if (inbound != null) subscriptions.add(inbound);
      // Local detachment only. Never log the user out on the server.
      client?.dispose();
      matrix.detach();
    }
    // Two overlapping restores can both see an empty registry after the
    // first withdrawal. Neither may start a conflicting session while
    // the old adapter is still draining.
    final previous = _closingCarrierBindings;
    if (bluetooth == null && subscriptions.isEmpty && retired.isEmpty) {
      return previous;
    }
    final closing = Completer<void>();
    _closingCarrierBindings = closing.future;
    Future<void> drain() async {
      try {
        await Future.wait<void>([
          ?previous,
          ?bluetooth,
          for (final subscription in subscriptions) subscription.cancel(),
          for (final adapter in retired) adapter.detach(),
        ]);
      } catch (error) {
        appendDebugLog('Carrier cleanup failed: ${error.runtimeType}');
      } finally {
        if (identical(_closingCarrierBindings, closing.future)) {
          _closingCarrierBindings = null;
        }
        closing.complete();
      }
    }

    unawaited(drain());
    return closing.future;
  }

  bool _matrixBindingCurrent(MatrixTransportAdapter? owner) =>
      owner != null &&
      !_disposed &&
      _contactApprovalResets == 0 &&
      identical(owner, _matrixTransport);

  /// Adapters may supply an independently owned limiter. Rebind only the
  /// ones created here, including when a Matrix adapter changes sign-in.
  NetworkLimiter? _bindCarrierBudget(TransportKind kind, NetworkLimiter? old) {
    if (old != null && !_limiters.owns(old)) return old;
    return _limiterFor(kind);
  }

  /// A private request to a sibling may ride an already working contact
  /// route. Pin this exact local session and its ordinary chat/group budget
  /// before sealing. Neither an address nor an observation creates access.
  HolderTurn? _privateCarrierTurn(
    TransportKind kind,
    bool Function() permitted, {
    ({String peer, String recipient, Object choice})? privateRoute,
  }) {
    final registry = _transportRegistry;
    final key = _snapshot.carrierInstance(kind);
    final profile = _contactApprovalOwner;
    final generation = appModeOwner;
    if (registry == null ||
        key == null ||
        profile == null ||
        generation == null) {
      return null;
    }
    final adapter = registry.adapterForInstance(key);
    final session = switch (kind) {
      TransportKind.xmpp => _xmppChannel,
      TransportKind.deltaChat => _emailChannel,
      TransportKind.matrix => _matrixTransport?.session,
      _ => null,
    };
    if (session == null) return null;
    final budget = _limiters.peek(_snapshot, kind);
    if (adapter is! RateLimited ||
        budget == null ||
        !identical((adapter as RateLimited).limiter, budget)) {
      return null;
    }

    final mailbox = session is EmailCarrierChannel
        ? base64Url.encode(session.config.mailboxKey)
        : null;
    bool active() {
      if (!identical(profile, _contactApprovalOwner) ||
          !identical(generation, appModeOwner) ||
          !identical(generation, _openedVaultGeneration) ||
          !identical(_transportRegistry, registry) ||
          !_carrierAllowed(kind) ||
          !identical(_limiters.peek(_snapshot, kind), budget)) {
        return false;
      }
      if (session is MatrixSession) {
        final config = _snapshot.matrixSession;
        return identical(adapter, _matrixTransport) &&
            identical(_matrixTransport?.session, session) &&
            MeshOwner.sessionCurrent(
              SessionCarrier.matrix,
              samePrincipal: session.userId == _snapshot._carrierOwner(kind),
              sameDevice: session.deviceId == config?['deviceId'],
              sameLogin: session.accessToken == config?['accessToken'],
              sameServer:
                  session.homeserver.toString() == config?['homeserver'],
              // HolderTurn independently pins the exact SDK incarnation.
              sdkOwned: _matrixClient != null,
            );
      }
      return identical(adapter, _carrierTransports[kind]) &&
          _carrierSessionCurrent(session, mailbox: mailbox);
    }

    return registry.holderTurn(
      key,
      authorized: () => active() && permitted(),
      privateRoute: privateRoute,
    );
  }
}

/// A one-use confirmation for one linked peer on one local account. No
/// address, login session or credential is copied into the review.
final class PrivateHolderReview {
  PrivateHolderReview._(
    this.deviceId,
    this.kind,
    this.mode,
    this._nonce,
    this._link,
    this._owner,
    this._current,
  );

  final String deviceId;
  final TransportKind kind;
  final PrivateHolderMode mode;
  final Object _nonce;
  final String _link;
  final String? _owner;
  final bool Function() _current;
}

// A reload can read the prior vault while a withdrawal is writing, or
// after its write failed but before the next flush. Keep only the rights
// to remove, scoped to this profile's save queue and exact signed link.
// Neither a vault nor a callback is retained. A replaced owner gets a new
// save queue and can never inherit these records.
final _holderWithdrawals = Expando<Map<String, _HolderWithdrawal>>();

final class _HolderWithdrawal {
  _HolderWithdrawal(this.link, this.recipient, this.disabled);
  final String? link;
  final String recipient;
  final Set<TransportKind>? disabled;
  bool writing = true;
}

extension PrivateHolderChoices on MessengerController {
  void _restoreHolderWithdrawals(VaultSnapshot restored) {
    _snapshot = restored;
    final pending = _holderWithdrawals[_snapshotSaves];
    if (pending == null || pending.isEmpty) return;
    final retry = _snapshotSaves.needsWrite();
    final retained = <String, _HolderWithdrawal>{};
    List<ContactRecord>? changed;
    for (var index = 0; index < restored.contacts.length; index++) {
      final peer = restored.contacts[index];
      final id = peer.deviceId;
      final record = pending[id];
      if (record == null ||
          (!record.writing && !retry) ||
          !peer.ownDevice ||
          record.recipient != _returnRecipient(peer) ||
          record.link != _privateLinkBinding(peer)) {
        continue;
      }
      retained[id] = record;
      final link = record.link;
      final disabled = record.disabled;
      var settings = peer.routing.privateHolder;
      if (disabled == null || link == null) {
        settings = const PrivateHolderSettings.off();
        _withdrawForwards((device) => device == id);
      } else {
        for (final kind in disabled) {
          final keep = settings.retainOtherRoutes(link, kind);
          settings = settings.reviewed(
            link: link,
            kind: kind,
            mode: PrivateHolderMode.off,
            owner: null,
          );
          _withdrawForwards(
            (device) => device == id,
            retain: settings.denied ? null : keep,
          );
        }
      }
      changed ??= List.of(restored.contacts);
      changed[index] = peer.copyWith(
        routing: peer.routing.copyWith(privateHolder: settings),
      );
    }
    pending.removeWhere((id, _) => !retained.containsKey(id));
    if (changed != null) _snapshot = _snapshot.copyWith(contacts: changed);
  }

  @visibleForTesting
  bool get supportsPrivatePathsForTesting => MeshOwner.isPrivatePathNative;

  @visibleForTesting
  Future<void> probePrivatePathForTesting(
    String terminal,
    TransportKind kind,
  ) => _probePrivatePath(terminal, kind);

  @visibleForTesting
  bool privatePathKnownForTesting(String device, TransportKind kind) {
    final peer = _contactByDeviceId(device);
    return peer != null && _privatePathKnown(peer, kind);
  }

  @visibleForTesting
  Map<String, String> privatePathsForTesting() => {
    for (final lease in _prunePrivatePaths(_now().toUtc()).routes.values)
      if (lease.live()) lease.proof.members.join('/'): lease.state.name,
  };

  @visibleForTesting
  void clearOwnDeviceRoleForTesting(String deviceId) {
    final peer = ownDevices.singleWhere((c) => c.deviceId == deviceId);
    _replaceContactRecord(peer.copyWith(ownDevice: false));
  }

  @visibleForTesting
  Future<bool> handleForwardedForTesting(TransportInboundEnvelope incoming) =>
      _handleForwardedIroh(incoming);

  @visibleForTesting
  String? forwardReturnForTesting(String device) {
    final route = _forwardReturnPaths[device];
    return route != null && _returnLinkCurrent(route) ? route.$1 : null;
  }

  @visibleForTesting
  bool Function()? prepareForwardReturnForTesting(
    ContactRecord sender,
    String endpoint,
  ) => _prepareForwardReturn(sender, sender.accountId, endpoint);

  String? _privateLinkBinding(ContactRecord peer) {
    final me = identity;
    final id = peer.deviceId;
    final cert = accountDevices?.deviceFor(id);
    if (me == null ||
        cert == null ||
        !peer.ownDevice ||
        cert.accountId != me.accountId ||
        cert.accountId != peer.accountId ||
        cert.encryptionKeyBase64 != peer.publicKeyBase64 ||
        cert.signingKeyBase64 != peer.signingPublicKeyBase64) {
      return null;
    }
    return _historyStamp([
      'private-link-v1',
      me.accountId,
      me.accountKeyPublicBase64,
      me.deviceId,
      me.publicKeyBase64,
      me.signingPublicKeyBase64,
      id,
      cert.linkedAt.microsecondsSinceEpoch,
      cert.encryptionKeyBase64,
      cert.signingKeyBase64,
    ]);
  }

  /// Legacy means this vault predates explicit local restrictions. It
  /// preserves only the existing behavior for confirmed siblings.
  bool _privateHolderAllowed(ContactRecord peer) {
    final settings = peer.routing.privateHolder;
    return peer.ownDevice &&
        !_forwards.holderWrites.containsKey(peer.deviceId) &&
        (settings.isLegacy ||
            (!settings.denied &&
                settings.binding == _privateLinkBinding(peer)));
  }

  String? _privateRouteOwner(ContactRecord peer, TransportKind kind) {
    if (!PrivateHolderSettings.supported.contains(kind)) return null;
    final slot = _snapshot.carrierInstance(kind);
    final owner = _snapshot._carrierOwner(kind);
    final address = peer.carrierAddress(kind);
    if (slot == null ||
        owner == null ||
        address == null ||
        address.isEmpty ||
        address.length > 2048) {
      return null;
    }
    // A replacement login must never inherit a choice made for someone
    // else's account at the same legacy slot. No password, token, mailbox
    // key or other secret is used to identify an installation.
    return _historyStamp([
      'private-route-v1',
      kind.name,
      slot.$2,
      owner,
      if (kind == TransportKind.matrix) _snapshot.matrixSession?['homeserver'],
      address,
    ]);
  }

  PrivateHolderMode _privateRouteMode(ContactRecord peer, TransportKind kind) {
    final settings = peer.routing.privateHolder;
    final allowed = _privateHolderAllowed(peer);
    // Pre-review vaults have no owner pin. Keep their existing policy
    // for confirmed siblings without synthesizing a stored grant.
    return settings.mode(
      kind,
      allowed && !settings.isLegacy ? _privateRouteOwner(peer, kind) : null,
      currentLink: allowed,
      legacyRoute: true,
    );
  }

  /// A saved choice cannot override current membership, a detached
  /// carrier or disabled routes. Offline accounts remain configured.
  PrivateHolderMode privateHolderMode(String deviceId, TransportKind kind) {
    final peer = _contactByDeviceId(deviceId);
    if (peer == null ||
        !peer.ownDevice ||
        _forwardPermission(peer) == null ||
        peer.carrierAddress(kind) == null ||
        _snapshot.carrierInstance(kind) == null) {
      return PrivateHolderMode.off;
    }
    return _privateRouteMode(peer, kind);
  }

  /// Merge keeps ordinary dispatch order. Relay gives this sibling
  /// priority for private fallback via the chosen live carrier. Neither
  /// publishes a route, copies a login or overrides a direct delivery.
  PrivateHolderReview? reviewPrivateHolder({
    required String deviceId,
    required TransportKind kind,
    required PrivateHolderMode mode,
  }) {
    final broker = _forwards;
    broker.review = null;
    final peer = _contactByDeviceId(deviceId);
    final me = identity;
    final list = accountDevices;
    final cert = list?.deviceFor(deviceId);
    if (me == null ||
        peer == null ||
        !peer.ownDevice ||
        cert == null ||
        mode == PrivateHolderMode.replace ||
        !PrivateHolderSettings.supported.contains(kind) ||
        _historyInactive ||
        !conestActive ||
        broker.holderWrites.containsKey(deviceId) ||
        list!.revoked.containsKey(deviceId) ||
        !_localHolderConfirmed(me, list) ||
        !_historyDispatchCurrent(me, peer, cert)) {
      return null;
    }
    final epoch = _captureHistoryPeer(cert);
    final link = _privateLinkBinding(peer);
    if (epoch == null || link == null) return null;
    final enabling = mode != PrivateHolderMode.off;
    final owner = enabling ? _privateRouteOwner(peer, kind) : null;
    final started = _now();
    bool current() {
      final live = _contactByDeviceId(deviceId);
      final age = _now().difference(started);
      return identical(broker, _forwards) &&
          !age.isNegative &&
          age < const Duration(minutes: 2) &&
          conestActive &&
          live != null &&
          _historyPeerCurrent(deviceId, epoch) &&
          _historyDispatchCurrent(me, live, cert) &&
          _localHolderConfirmed(me, accountDevices) &&
          _privateLinkBinding(live) == link &&
          (!enabling || _privateRouteOwner(live, kind) == owner);
    }

    final pin = enabling ? _privateCarrierTurn(kind, current) : null;
    if (enabling && (owner == null || pin == null)) return null;
    final nonce = Object();
    broker.review = nonce;
    return PrivateHolderReview._(
      deviceId,
      kind,
      mode,
      nonce,
      link,
      owner,
      () => pin?.current ?? current(),
    );
  }

  Future<bool> confirmPrivateHolder(
    PrivateHolderReview review, {
    required bool consent,
  }) async {
    final broker = _forwards;
    if (!identical(broker.review, review._nonce)) return false;
    broker.review = null;
    if (!consent || !review._current()) return false;
    final peer = _contactByDeviceId(review.deviceId);
    if (peer == null || broker.holderWrites.containsKey(review.deviceId)) {
      return false;
    }
    final next = peer.routing.privateHolder.reviewed(
      link: review._link,
      kind: review.kind,
      mode: review.mode,
      owner: review._owner,
    );
    return _storePrivateHolder(
      peer,
      next,
      review._current,
      withdrawing: review.mode == PrivateHolderMode.off,
      route: review.kind,
      retain: review.mode == PrivateHolderMode.off && !next.denied
          ? peer.routing.privateHolder.retainOtherRoutes(
              review._link,
              review.kind,
            )
          : null,
    );
  }

  /// Withdrawal is immediate even while an account is offline or the
  /// preceding confirmation is waiting for storage.
  Future<bool> withdrawPrivateHolder(String deviceId) async {
    final peer = _contactByDeviceId(deviceId);
    if (_disposed ||
        _contactApprovalOwner == null ||
        peer == null ||
        !peer.ownDevice) {
      return false;
    }
    _forwards.review = null;
    return _storePrivateHolder(
      peer,
      const PrivateHolderSettings.off(),
      () => true,
      withdrawing: true,
    );
  }

  Future<bool> _storePrivateHolder(
    ContactRecord peer,
    PrivateHolderSettings next,
    bool Function() current, {
    required bool withdrawing,
    TransportKind? route,
    bool Function(String? binding)? retain,
  }) async {
    final id = peer.deviceId;
    final broker = _forwards;
    final profile = _contactApprovalOwner;
    if (profile == null) return false;
    final nonce = Object();
    broker.holderWrites[id] = nonce;
    bool owns() =>
        !_disposed &&
        identical(profile, _contactApprovalOwner) &&
        identical(_forwards, broker) &&
        identical(broker.holderWrites[id], nonce);

    bool sameLink(ContactRecord live) =>
        live.deviceId == id &&
        live.ownDevice &&
        live.accountId == peer.accountId &&
        live.pairingRequestId == peer.pairingRequestId &&
        live.revivedAt == peer.revivedAt &&
        MessengerController._sameKeys(peer, live);

    bool unchanged() {
      if (!owns()) return false;
      final live = _contactByDeviceId(id);
      return live != null &&
          sameLink(live) &&
          identical(peer.routing.privateHolder, live.routing.privateHolder);
    }

    VaultSnapshot apply(VaultSnapshot source) => source.copyWith(
      contacts: [
        for (final live in source.contacts)
          if (sameLink(live))
            live.copyWith(routing: live.routing.copyWith(privateHolder: next))
          else
            live,
      ],
    );

    try {
      if (!unchanged()) return false;
      if (withdrawing || next.denied) {
        // Restrict immediately, including while an older approval is
        // blocked writing its candidate. It no longer owns this link.
        final pending = _holderWithdrawals[_snapshotSaves] ??= {};
        final previous = pending[id];
        final link = _privateLinkBinding(peer);
        final recipient = _returnRecipient(peer);
        final same =
            previous != null &&
            previous.link == link &&
            previous.recipient == recipient;
        final record = pending[id] = _HolderWithdrawal(
          link,
          recipient,
          next.denied || route == null || (same && previous.disabled == null)
              ? null
              : {if (same) ...?previous.disabled, route},
        );
        _snapshot = apply(_snapshot);
        _withdrawForwards((device) => device == id, retain: retain);
        _forwardReturnPaths.removeWhere(
          (_, path) => path.$1 == peer.irohEndpointId,
        );
        // A failed write leaves both the restriction and the pruned queue
        // in memory. A lifecycle flush must publish them together.
        try {
          await _saveSnapshotSilently(notify: false, retryOnFlush: true);
          if (identical(pending[id], record)) pending.remove(id);
        } finally {
          record.writing = false;
        }
      } else {
        // Keep the previous restriction in memory and in unrelated saves
        // until the reviewed carrier is still live at atomic publication.
        try {
          await _publishVaultDecision(
            current: unchanged,
            withinWindow: current,
            apply: apply,
          );
          if (owns()) {
            _holderWithdrawals[_snapshotSaves]?.remove(id);
            _transportRegistry?.withdrawQueuedHolders(
              (device) => device == id,
              previousChoice: peer.routing.privateHolder,
            );
          }
        } on StateError {
          if (!unchanged() || !current()) return false;
          rethrow;
        }
      }
      if (!owns()) return false;
      final live = _contactByDeviceId(id);
      if (live == null || !sameLink(live)) return false;
      final persisted = live.routing.privateHolder;
      if (!identical(next, persisted) &&
          jsonEncode(persisted.toJson()) != jsonEncode(next.toJson())) {
        return false;
      }
      broker.holderWrites.remove(id);
      _retirePrivatePaths(id);
      if (conestActive &&
          live.canSendOutbound &&
          !isOwnDeviceUnconfirmed(live)) {
        unawaited(
          _sendReciprocalContactExchange(
            live,
            recipientKnowsIdentity: true,
            requestPeerCapabilities: _privatePathOffer(live) != null,
          ).then<void>((_) {}).catchError((Object _) {}),
        );
      }
      return true;
    } finally {
      if (owns()) broker.holderWrites.remove(id);
      if (!_disposed && identical(_forwards, broker)) notifyListeners();
    }
  }
}

typedef PrivateHolderAccount = ({
  TransportKind kind,
  String name,
  PrivateHolderMode mode,
  bool available,
});
typedef PrivateHolderCommit = Future<bool> Function();

/// One optional form suggestion. The authenticated sibling address already
/// contains this ID. No server, provider session or password is exported.
typedef PrivateMatrixLoginHint = ({
  String userId,
  String? Function({required bool consent}) confirm,
});

/// A point-in-time view for Settings. It contains display names and local
/// actions only. The controller retains all checks and account ownership.
final class PrivateHolderEditor {
  const PrivateHolderEditor({
    required this.deviceName,
    required this.accounts,
    required this.sharing,
    required this.changes,
    required this.current,
    required this.prepare,
    required this.withdraw,
    this.matrixLogin,
  });

  final String deviceName;
  final List<PrivateHolderAccount> accounts;
  final bool sharing;
  final Listenable changes;
  final bool Function() current;
  final PrivateHolderCommit? Function(TransportKind, PrivateHolderMode) prepare;
  final PrivateHolderCommit withdraw;
  final PrivateMatrixLoginHint? matrixLogin;
}

extension PrivateHolderPreferences on MessengerController {
  static final _matrixDisplayId = RegExp(
    r'^@[a-zA-Z0-9._+=/-]+:[a-zA-Z0-9.-]+(:[0-9]{1,5})?$',
  );

  // Never fall back to raw provider configuration, a status message,
  // transport secret or URL when a display address is unavailable.
  String? _holderAccountName(TransportKind kind) {
    final name = _snapshot._carrierOwner(kind);
    if (name == null || name.length > 255) return null;
    final valid = kind == TransportKind.matrix
        ? _matrixDisplayId
        : RegExp(r'^[a-zA-Z0-9._+=-]+@[a-zA-Z0-9.-]+$');
    return valid.hasMatch(name) ? name : null;
  }

  /// Never fill a form over a saved login, a pending provider request or
  /// a separate personal account. A refused first login can be tried again.
  bool get canPrefillMatrixId {
    final client = _matrixClient;
    return !_historyInactive &&
        _contactApprovalOwner != null &&
        _matrixBindingCurrent(_matrixTransport) &&
        _matrixAllowed &&
        _snapshot.matrixSession == null &&
        _matrixTransport?.session == null &&
        _matrixInteractiveChange == null &&
        client?.personalMatrixAccount != true &&
        client?.switchingAccount != true &&
        client?.hasInactiveAccounts != true &&
        client?.userId == null &&
        client?.primaryUserId == null &&
        (client == null || client.state == MatrixClientState.signedOut);
  }

  /// This action only prefills an empty device's normal sign-in form.
  PrivateMatrixLoginHint? _matrixLoginHint(
    ContactRecord peer,
    ContactRecord? Function() linked,
  ) {
    final me = identity;
    final advertised = MatrixAddress.decode(peer.matrixAddress);
    final published = peer.matrixAddressAt;
    if (me == null ||
        advertised == null ||
        published == null ||
        !_matrixDisplayId.hasMatch(advertised.userId) ||
        advertised.deviceId == _matrixDeviceIdFor(me)) {
      return null;
    }
    final account = matrixAccountGuard();
    final client = _matrixClient;
    final changed = _matrixAccountChange;
    final permitted = _forwardPermission(peer);
    if (permitted == null) return null;
    final started = _now();
    bool current() {
      final elapsed = _now().difference(started);
      final settings = identity?.connectivity;
      if (elapsed.isNegative ||
          elapsed >= const Duration(minutes: 2) ||
          !account() ||
          !permitted() ||
          settings == null ||
          !canPrefillMatrixId ||
          !identical(changed, _matrixAccountChange) ||
          !identical(client, _matrixClient)) {
        return false;
      }
      final live = linked();
      return live != null &&
          live.matrixAddress == peer.matrixAddress &&
          live.matrixAddressAt == published &&
          live.trustedAt == peer.trustedAt &&
          live.routing.effectivePolicy(TransportKind.matrix, settings) !=
              TransportPolicy.disabled;
    }

    if (!current()) return null;
    var used = false;
    return (
      userId: advertised.userId,
      confirm: ({required bool consent}) {
        if (used) return null;
        used = true;
        return consent && current() ? advertised.userId : null;
      },
    );
  }

  bool _holderAccountReady(ContactRecord peer, TransportKind kind) {
    final settings = identity?.connectivity;
    if (settings == null ||
        _privateRouteOwner(peer, kind) == null ||
        isOwnDeviceUnconfirmed(peer) ||
        !_carrierAllowed(kind) ||
        (_limiters.peek(_snapshot, kind)?.isResting ?? true)) {
      return false;
    }
    final policy = peer.routing.effectivePolicy(kind, settings);
    if (policy != TransportPolicy.automatic &&
        policy != TransportPolicy.preferred) {
      return false;
    }
    final ready = switch (kind) {
      TransportKind.xmpp => _xmppChannel?.state == XmppCarrierState.connected,
      TransportKind.deltaChat =>
        _emailChannel?.state == EmailCarrierState.connected,
      TransportKind.matrix => _matrixTransport?.status.syncing == true,
      _ => false,
    };
    if (!ready) return false;
    final pin = _privateCarrierTurn(kind, () => true);
    if (pin == null) return false;
    pin.cancel();
    return true;
  }

  /// Open only for a member already present in the signed list. An offline
  /// peer can still be withdrawn, including while its account is stopped.
  PrivateHolderEditor? privateHolderEditor(String deviceId) {
    final peer = _contactByDeviceId(deviceId);
    final owner = _forwards;
    final profile = _contactApprovalOwner;
    if (_historyInactive ||
        profile == null ||
        peer == null ||
        !peer.ownDevice ||
        accountDevices?.revoked.containsKey(deviceId) == true) {
      return null;
    }
    final link = _privateLinkBinding(peer);
    if (link == null) return null;
    final choice = peer.routing.privateHolder;
    final devices = identity?.accountDeviceList;
    Object? session(TransportKind kind) => switch (kind) {
      TransportKind.xmpp => _xmppChannel,
      TransportKind.deltaChat => _emailChannel,
      TransportKind.matrix => _matrixTransport?.session,
      _ => null,
    };
    // A restart can reuse the adapter and the exact same public account
    // and channel. A pre-restart selection must still be reviewed again.
    HolderConnection? connection(TransportKind kind) => switch (kind) {
      TransportKind.matrix => _matrixTransport?.holderConnection,
      _ => _carrierTransports[kind]?.holderConnection,
    };
    final options = <PrivateHolderAccount>[];
    final bindings = <TransportKind, String?>{};
    final stamps =
        <
          TransportKind,
          (String?, String?, WeakReference<Object>?, HolderConnection?)
        >{};
    for (final kind in PrivateHolderSettings.supported) {
      final name = _holderAccountName(kind);
      final active = session(kind);
      stamps[kind] = (
        name,
        peer.carrierAddress(kind),
        active == null ? null : WeakReference(active),
        connection(kind),
      );
      if (name == null) continue;
      bindings[kind] = _privateRouteOwner(peer, kind);
      options.add((
        kind: kind,
        name: name,
        available: _holderAccountReady(peer, kind),
        mode: _privateRouteMode(peer, kind),
      ));
    }
    bool current() {
      if (_historyInactive ||
          !identical(owner, _forwards) ||
          !identical(profile, _contactApprovalOwner) ||
          !identical(devices, identity?.accountDeviceList)) {
        return false;
      }
      final live = _contactByDeviceId(deviceId);
      if (live == null ||
          !live.ownDevice ||
          live.accountId != peer.accountId ||
          live.pairingRequestId != peer.pairingRequestId ||
          live.revivedAt != peer.revivedAt ||
          !MessengerController._sameKeys(peer, live) ||
          live.deviceName != peer.deviceName ||
          !identical(choice, live.routing.privateHolder)) {
        return false;
      }
      for (final entry in stamps.entries) {
        final kind = entry.key;
        final (name, address, watched, selected) = entry.value;
        final active = session(kind);
        if (!sameHolderConnection(selected, connection(kind)) ||
            name != _holderAccountName(kind) ||
            address != live.carrierAddress(kind) ||
            (watched == null
                ? active != null
                : active == null || !identical(watched.target, active))) {
          return false;
        }
      }
      return true;
    }

    // Recheck the exact signed link and current account at both gesture
    // boundaries. Do not rely on the label or the displayed status. A
    // changed or paused peer can still have its access withdrawn.
    ContactRecord? linked() {
      if (!current()) return null;
      final live = _contactByDeviceId(deviceId);
      if (live == null || _privateLinkBinding(live) != link) return null;
      return live;
    }

    return PrivateHolderEditor(
      deviceName: (peer.deviceName ?? peer.alias)
          .replaceAll(
            RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]'),
            '',
          )
          .trim(),
      accounts: List.unmodifiable(options),
      sharing: !choice.denied,
      matrixLogin: _matrixLoginHint(peer, linked),
      changes: this,
      current: current,
      prepare: (kind, mode) {
        bool usable() {
          final live = linked();
          if (live == null ||
              !bindings.containsKey(kind) ||
              bindings[kind] != _privateRouteOwner(live, kind)) {
            return false;
          }
          if (mode == PrivateHolderMode.off) return true;
          final me = identity;
          final list = accountDevices;
          final cert = list?.deviceFor(deviceId);
          return bindings[kind] != null &&
              me != null &&
              cert != null &&
              !list!.revoked.containsKey(deviceId) &&
              _localHolderConfirmed(me, list) &&
              _historyDispatchCurrent(me, live, cert) &&
              _holderAccountReady(live, kind);
        }

        if (!usable()) return null;
        final review = reviewPrivateHolder(
          deviceId: deviceId,
          kind: kind,
          mode: mode,
        );
        if (review == null) return null;
        return () async =>
            usable() && await confirmPrivateHolder(review, consent: true);
      },
      withdraw: () async =>
          linked() != null && await withdrawPrivateHolder(deviceId),
    );
  }
}

part of 'messenger_controller.dart';

extension _ConversationJoin on MessengerController {
  String? _originBinding(ContactRecord child) {
    final me = identity;
    final anchor = child.accountAnchorDeviceId;
    final key = child.accountKeyBase64;
    final signing = child.signingPublicKeyBase64;
    if (me == null ||
        anchor == null ||
        key == null ||
        signing == null ||
        key.isEmpty ||
        signing.isEmpty ||
        child.publicKeyBase64.isEmpty ||
        child.ownDevice ||
        !child.canSendOutbound ||
        child.accountKeysDiffer) {
      return null;
    }
    return deletionOriginBinding(
      owner: me.deviceId,
      ownerKey: me.publicKeyBase64,
      anchor: anchor,
      account: child.accountId,
      accountKey: key,
      device: child.deviceId,
      encryption: child.publicKeyBase64,
      signing: signing,
    );
  }

  /// The statement, certificates, monotonic version and revocations were
  /// verified by the caller. Build one local snapshot before any callbacks.
  Future<void> _installLinkedDevices(
    Object owner,
    ContactRecord current,
    String accountKey,
    AccountDeviceList list,
    Set<String> revoked,
  ) async {
    final source = _snapshot;
    final me = source.identity;
    if (me == null || !identical(owner, appModeOwner)) return;
    final into = current.deviceId;
    final anchor = current.copyWith(
      accountKeyBase64: accountKey,
      accountDeviceListVersion: list.version,
      accountRevokedDeviceIds: revoked.toList(),
      deviceName: list.deviceFor(into)?.name,
    );
    final candidates = {
      into,
      for (final device in list.devices) device.deviceId,
    };
    final contacts = <ContactRecord>[];
    final positions = <String, int>{};
    final duplicate = <String>{};
    final parents = <String>{};
    for (final contact in source.contacts) {
      final id = contact.deviceId;
      final parent = contact.accountAnchorDeviceId;
      if (parent == into &&
          (!candidates.contains(id) || revoked.contains(id))) {
        continue;
      }
      if (parent != null && candidates.contains(parent)) parents.add(parent);
      if (candidates.contains(id)) {
        if (positions.containsKey(id)) duplicate.add(id);
        positions[id] = contacts.length;
      }
      contacts.add(id == into ? anchor : contact);
    }
    if (duplicate.contains(into)) return;
    final mine = accountDevices;
    final added = <DeviceCert>[];
    final joins = <String>[];
    final chats = <String, ConversationRecord>{};
    final ambiguous = <String>{};
    var indexed = false;
    Map<String, String>? origins;
    for (final cert in list.devices) {
      final id = cert.deviceId;
      if (id == into) continue;
      final index = positions[id];
      final other = index == null ? null : contacts[index];
      final sibling = other?.accountAnchorDeviceId == into;
      if (!indexed && other != null && !sibling) {
        indexed = true;
        for (final chat in source.conversations) {
          if (chat.kind != ConversationKind.direct ||
              !candidates.contains(chat.peerDeviceId)) {
            continue;
          }
          if (chats.containsKey(chat.peerDeviceId)) {
            ambiguous.add(chat.peerDeviceId);
          }
          chats[chat.peerDeviceId] = chat;
        }
      }
      final decision = joinDevice(
        present: other != null,
        sameAnchor: sibling,
        reserved:
            id == me.deviceId ||
            mine?.deviceFor(id) != null ||
            revoked.contains(id) ||
            other?.ownDevice == true,
        ambiguous:
            duplicate.contains(id) ||
            (!sibling &&
                other != null &&
                (ambiguous.contains(id) || ambiguous.contains(into))),
        unavailable:
            other != null &&
            (!other.canSendOutbound || other.accountKeysDiffer),
        linkedElsewhere: !sibling && other?.isLinkedDevice == true,
        conflictingAccount:
            other?.accountKeyBase64 != null &&
            other!.accountKeyBase64 != accountKey,
        children: parents.contains(id),
        matchingKeys:
            other != null &&
            other.publicKeyBase64 == cert.encryptionKeyBase64 &&
            other.signingPublicKeyBase64 == cert.signingKeyBase64,
      );
      if (decision == JoinDevice.ignore) continue;
      final linked = _linkedDeviceRecord(anchor, cert, existing: other);
      if (linked == null) continue;
      if (decision == JoinDevice.add) {
        contacts.add(linked);
        added.add(cert);
        continue;
      }
      contacts[index!] = linked;
      if (decision != JoinDevice.absorb) continue;
      joins.add(id);
      // A deletion can precede the very first row. Keep this binding even
      // when the former contact has no conversation yet.
      if (source.directDeletionKeys.isNotEmpty) {
        final binding = _originBinding(linked);
        if (binding != null) {
          retainDeletionOrigin(
            origins ??= Map.of(source.directDeletionOrigins),
            binding,
            other!.accountId,
            VaultSnapshot.directDeletionLimit,
          );
        }
      }
    }

    final merged = _joinChats(source, chats, joins, into);
    if (_historyInactive ||
        !identical(source, _snapshot) ||
        !identical(owner, appModeOwner)) {
      return;
    }
    _snapshot = source.copyWith(
      contacts: contacts,
      conversations: merged,
      directDeletionOrigins: origins == null
          ? null
          : Map<String, String>.unmodifiable(origins),
    );
    if (merged != null) {
      _digestCache = null;
      _markConversationMutationForBatch();
    }
    for (final _ in joins) {
      if (!identical(owner, appModeOwner)) return;
      setStatus(
        '${current.alias} now shows one chat for their devices; one of '
        'them was a separate contact.',
      );
    }
    if (!identical(owner, appModeOwner)) return;
    await _saveSnapshotSilently(notify: true);
    for (final cert in added) {
      if (!identical(owner, appModeOwner)) return;
      if (_contactByDeviceId(cert.deviceId)?.accountAnchorDeviceId != into) {
        continue;
      }
      setStatus('${current.alias} added a device: ${cert.name}.');
    }
  }

  List<ConversationRecord>? _joinChats(
    VaultSnapshot source,
    Map<String, ConversationRecord> chats,
    List<String> joins,
    String into,
  ) {
    final absorbed = [for (final id in joins) ?chats[id]];
    if (absorbed.isEmpty) return null;
    // A missing anchor chat has no read mark. Using the usual placeholder
    // stamped with now would mark every previously unseen message read.
    final target =
        chats[into] ??
        ConversationRecord(
          id: _crypto.conversationIdFor(into),
          kind: ConversationKind.direct,
          peerDeviceId: into,
          messages: const [],
        );
    var read = target.lastReadAt;
    DateTime? firstArrival;
    final seen = {for (final row in target.messages) row.id};
    final messages = List<ChatMessage>.of(target.messages);
    final cuts = <int>[];
    for (final chat in absorbed) {
      final mark = chat.lastReadAt;
      if (mark != null && (read == null || mark.isAfter(read))) read = mark;
      for (final row in chat.messages) {
        if (!seen.add(row.id)) continue;
        messages.add(row);
        if (chats[into] == null &&
            !row.outbound &&
            read == null &&
            (firstArrival == null || row.arrivedAt.isBefore(firstArrival))) {
          firstArrival = row.arrivedAt;
        }
      }
      cuts.add(messages.length);
    }
    // Older readers infer a mark from the last creation time if no
    // value is stored. Leave the first unobserved arrival strictly ahead.
    if (read == null && firstArrival != null) {
      read = adjustReadClock(
        ReadClock.importHistory,
        null,
        firstArrival,
        edge: firstArrival,
      );
    }
    final ordered = HistoryOrder<ChatMessage>(
      timestamp: (row) => row.createdAt.microsecondsSinceEpoch,
      id: (row) => row.id,
    ).join(messages, cuts);
    final joined = target.copyWith(
      messages: _OwnedChatHistory(ordered),
      lastReadAt: read,
    );
    return [
      for (final chat in source.conversations)
        if (chat.kind != ConversationKind.direct)
          chat
        else if (chat.peerDeviceId == into)
          joined
        else if (!joins.contains(chat.peerDeviceId))
          chat,
      if (chats[into] == null) joined,
    ];
  }

  /// A hidden record for [cert], another device of [anchor]'s account: the
  /// contact's settings, with the device's own keys and nothing yet known
  /// about how to reach it.
  ContactRecord? _linkedDeviceRecord(
    ContactRecord anchor,
    DeviceCert cert, {
    ContactRecord? existing,
  }) {
    // Only what is the person's, plus the device's own keys; nothing about
    // trust, verification, pairing or reachability is carried over.
    final anchorJson = anchor.toJson();
    final previous = existing?.toJson();
    final json = <String, dynamic>{
      'accountId': anchor.accountId,
      'deviceId': cert.deviceId,
      'alias': anchor.alias,
      'displayName': anchor.displayName,
      'bio': anchor.bio,
      'relayCapable': false,
      'publicKeyBase64': cert.encryptionKeyBase64,
      'signingPublicKeyBase64': cert.signingKeyBase64,
      if (cert.irohEndpointId != null) 'irohEndpointId': cert.irohEndpointId,
      'routeHints': previous?['routeHints'] ?? const <Object>[],
      'safetyNumber': '',
      'trustedAt':
          existing?.trustedAt.toUtc().toIso8601String() ??
          _now().toUtc().toIso8601String(),
      'pairingState': ContactPairingState.accepted.name,
      if (anchorJson['routing'] != null) 'routing': anchorJson['routing'],
      'accountAnchorDeviceId': anchor.deviceId,
      'accountKey': anchor.accountKeyBase64,
      'deviceName': cert.name,
      if (existing != null && previous != null) ...{
        if (previous['capabilities'] != null)
          'capabilities': previous['capabilities'],
        if (previous['featureCapabilities'] != null)
          'featureCapabilities': previous['featureCapabilities'],
        'featureCapabilityVersion': existing.featureCapabilityVersion,
        if (previous['carrierAddresses'] != null)
          'carrierAddresses': previous['carrierAddresses'],
        if (previous['siblingsHeardAt'] != null)
          'siblingsHeardAt': previous['siblingsHeardAt'],
      },
    };
    try {
      return ContactRecord.fromJson(json);
    } catch (_) {
      return null;
    }
  }
}

part of 'messenger_controller.dart';

final class _GroupPublicationChanged extends StateError {
  _GroupPublicationChanged() : super('The group changed meanwhile; try again.');
}

// Use values only. Neither live group lists nor local private keys belong in
// a review that a caller may hold while the account changes.
typedef _GroupDeviceBinding = ({
  Object session,
  String actorId,
  String actorAccountId,
  String actorKey,
  String? actorSigningKey,
  String groupId,
  int membershipVersion,
  bool confirmNewDevices,
  String accountId,
  String accountKey,
  GroupAccountRole role,
  int pinnedVersion,
  String pinnedDigest,
  int epoch,
  int offeredVersion,
  String offeredDigest,
  DeviceCert certificate,
});

/// Only this controller session can issue a review. A decision targets its
/// exact signed membership and certificate, never a name or device ID alone.
final class GroupDeviceReview {
  const GroupDeviceReview._(this._binding, this._head);

  final _GroupDeviceBinding _binding;
  final String _head;

  String get groupId => _binding.groupId;
  String get accountId => _binding.accountId;
  String get accountKeyBase64 => _binding.accountKey;
  GroupAccountRole get role => _binding.role;
  DeviceCert get certificate => _binding.certificate;
}

/// One invitation in one unlocked profile. Retain the public device proof
/// and contact binding only, never the owner's private identity record.
final class _GroupJoin {
  _GroupJoin({
    required this.group,
    required this.sender,
    required this.at,
    required this.proofId,
    required this.root,
    required this.recipient,
    required this.accountKey,
    required this.session,
    required this.history,
  });

  final GroupRecord group;
  final ContactRecord sender;
  final DateTime at;
  final String proofId;
  final String? root;
  final GroupMemberProfile recipient;
  final String? accountKey;
  final Object session;
  final GroupHistoryCoordinator history;
  bool needsPull = false;
  bool recovering = false;
  bool resumeRequested = false;
}

/// Only keep recipient identities and whether the first attempt failed.
/// The current list, current membership and live routes are read at send time.
typedef _AnnouncementTarget = ({String account, bool retry});
typedef _DeferredAnnouncement = ({
  Object session,
  String device,
  String account,
  Map<String, _AnnouncementTarget> recipients,
});

final class _GroupAnnouncementBacklog {
  final waiting = <String, _DeferredAnnouncement>{};
  final ready = <String, _DeferredAnnouncement>{};
  Object generation = Object();
  int running = 0;

  void retire() {
    generation = Object();
    waiting.clear();
    ready.clear();
    running = 0;
  }
}

/// A slow send must not lose a newer list. At most one successor is
/// needed, since each signed list includes all prior revocations.
final class _GroupAnnouncement {
  _GroupAnnouncement(this.session);
  final Object session;
  Map<String, Object?>? source;
  int? version;
  bool? listed;
  bool pending = false;

  void offer(IdentityRecord me, GroupRecord group) {
    final member = group.memberDeviceIds.contains(me.deviceId);
    if (identical(source, me.accountDeviceList) &&
        version == group.membershipVersion &&
        listed == member) {
      return;
    }
    source = me.accountDeviceList;
    version = group.membershipVersion;
    listed = member;
    pending = true;
  }
}

/// Wake an eligible sibling row when its other transport releases the ID.
/// Remember only the identifiers. The vault owns the only pending payload.
final class _SiblingReplay {
  final waiting = <String, Set<String>>{};
  final requested = <String>{};

  void clear() {
    waiting.clear();
    requested.clear();
  }
}

/// Groups by account (M29): the controller side. Device lists seen in a
/// group, the resolved group (member accounts' effective devices), the
/// owner's automatic membership records, and the announcements between
/// devices.
///
/// What a membership record means is decided by the signed history
/// (`group_membership_history.dart`), from the record and the lists its
/// digests name. Nothing here decides that. This file keeps this device's
/// view of the lists, applies it to the group the rest of the app reads, and
/// writes the records only the owner's app writes.
extension GroupAccountsController on MessengerController {
  static const int _maxListsPerMessage = 16;
  static const int _maxCutoffsPerMessage = 64;
  static const _newAdminDeviceDelay = GroupAuthorityCore.adminProjectionDelay;

  /// Tests shorten the wait before the owner's app writes a record.
  @visibleForTesting
  void setOwnerWriterDelayForTesting(Duration delay) {
    _ownerWriterDelay = delay;
    _ownerRecordWindow = delay;
  }

  // ---- State ----------------------------------------------------------

  void _loadGroupAccountState() {
    _clearPendingJoins();
    final pending = _snapshot.parkedSiblingEnvelopes;
    if (pending.isNotEmpty) {
      final retained = _retainedSiblings(_now().toUtc());
      if (retained.length != pending.length) {
        _snapshot = _snapshot.copyWith(parkedSiblingEnvelopes: retained);
      }
    }
    _pinnedLists = PinnedListStore.fromJson(_snapshot.pinnedDeviceLists);
    _deviceListViews.clear();
    _siblingAnnounces.clear();
    _deviceFirstSeenStore
      ..clear()
      ..addAll({
        for (final entry in _snapshot.groupDeviceFirstSeen.entries)
          if (DateTime.tryParse(entry.value) case final at?)
            entry.key: at.toUtc(),
      });
  }

  /// Verified lists only enter a view: those stored are checked again
  /// against the key the group's signed record holds for the account.
  Future<void> _rebuildDeviceListViews() async {
    final pins = _pinnedLists;
    final targets = <String, Map<String, List<DeviceListView>>>{};
    for (final group in _snapshot.groups) {
      if (group.memberAccounts.isEmpty) continue;
      final view = _viewOf(group.groupId);
      for (final entry in group.memberAccounts) {
        final keys = targets.putIfAbsent(entry.accountId, () => {});
        keys.putIfAbsent(entry.accountKeyBase64, () => []).add(view);
      }
    }
    // One pass over retained evidence. A global prefix can hide the newest
    // revocation behind unrelated groups' older records on restart.
    for (final digest in pins.digests.toList(growable: false)) {
      final list = pins.get(digest);
      if (list == null) continue;
      final keys = targets[list.accountId];
      if (keys == null) continue;
      for (final MapEntry(key: key, value: views) in keys.entries) {
        if (!pins.isVerified(digest, key)) {
          final verified = await list.verify(key);
          if (_disposed || !identical(pins, _pinnedLists)) return;
          if (!verified) continue;
          pins.markVerified(digest, key);
        }
        for (final view in views) {
          view.offerVerified(list, accountKey: key);
        }
      }
    }
    _resolveAllGroups();
  }

  void _resolveAllGroups() {
    final groups = [
      for (final group in _snapshot.groups) _resolveAccountsIn(group),
    ];
    _snapshot = _snapshot.copyWith(groups: groups);
  }

  DeviceListView _viewOf(String groupId) => _deviceListViews.putIfAbsent(
    groupId,
    () => DeviceListView(groupId: groupId),
  );

  /// The lists a membership record pins reach the vault before the record
  /// reaches the journal: a restart then always finds them.
  Future<void> _savePinnedListsNow() async {
    if (_disposed) return;
    _persistPinnedLists();
    final pins = _pinnedLists;
    final generation = _contactApprovalGeneration;
    final saved = pins.digests.toList();
    await _saveSnapshotSilently(notify: false);
    if (_disposed ||
        !identical(pins, _pinnedLists) ||
        !identical(generation, _contactApprovalGeneration)) {
      throw StateError('The group changed meanwhile; try again.');
    }
    pins.markSaved(saved);
  }

  static const Duration _pendingLifetime = Duration(days: 7);

  /// Pending upgrades and announced profiles expire; what is still true is
  /// announced again by the devices themselves.
  void _expireGroupAccountState() {
    final cutoff = _now().toUtc().subtract(_pendingLifetime);
    for (final pending in _pendingUpgrades.values) {
      pending.removeWhere((_, value) => value.$3.isBefore(cutoff));
    }
    _pendingUpgrades.removeWhere((_, value) => value.isEmpty);
    for (final entry in _siblingAnnounceAt.entries.toList()) {
      if (entry.value.isAfter(cutoff)) continue;
      _siblingAnnounceAt.remove(entry.key);
      final parts = entry.key.split('|');
      _siblingAnnounces[parts.first]?.remove(parts.last);
    }
    _siblingAnnounces.removeWhere((_, value) => value.isEmpty);
    final groups = {for (final g in _snapshot.groups) g.groupId};
    _pendingUpgrades.removeWhere((id, _) => !groups.contains(id));
    _siblingAnnounces.removeWhere((id, _) => !groups.contains(id));
    _siblingAnnounceAt.removeWhere(
      (key, _) => !groups.contains(key.split('|').first),
    );
  }

  void _persistPinnedLists() {
    _expireGroupAccountState();
    // Lists named by a retained membership record stay pinned: the journal
    // keeps old records, and a restart rebuilds the history from them. The
    // pinned set grows with the records (re-pins are rate limited).
    _pinnedLists.evictUnpinned();
    // Times of devices of groups that are gone are dropped; the rest is
    // bounded.
    final groups = {for (final g in _snapshot.groups) g.groupId};
    _deviceFirstSeenStore.removeWhere(
      (key, _) => !groups.contains(key.split('|').first),
    );
    while (_deviceFirstSeenStore.length > 512) {
      _deviceFirstSeenStore.remove(_deviceFirstSeenStore.keys.first);
    }
    _snapshot = _snapshot.copyWith(
      pinnedDeviceLists: _pinnedLists.toJson(),
      groupDeviceFirstSeen: {
        for (final entry in _deviceFirstSeenStore.entries)
          entry.key: entry.value.toIso8601String(),
      },
    );
  }

  /// The group as this device acts on it: the signed record plus the
  /// effective devices of its member accounts (and minus the projected ones
  /// that stopped being effective). A group without accounts is returned as
  /// it is.
  GroupRecord _resolveAccountsIn(GroupRecord group) {
    if (group.memberAccounts.isEmpty &&
        group.siblingProfiles.isEmpty &&
        group.suppressedDeviceIds.isEmpty) {
      return group;
    }
    final signed = group.signedView;
    final view = _viewOf(signed.groupId);
    for (final entry in signed.memberAccounts) {
      final list = _pinnedLists.get(entry.listDigest);
      if (list != null &&
          _pinnedLists.isVerified(entry.listDigest, entry.accountKeyBase64)) {
        view.absorbPinned(list, accountKey: entry.accountKeyBase64);
      }
    }
    // This device's own account list: known without being told.
    final me = _snapshot.identity;
    final own = accountDevices;
    if (me != null && own != null && me.accountKeyPublicBase64 != null) {
      for (final entry in signed.memberAccounts) {
        if (entry.accountKeyBase64 == me.accountKeyPublicBase64 &&
            entry.accountId == own.accountId) {
          view.offerVerified(own, accountKey: entry.accountKeyBase64);
        }
      }
    }
    final resolution = resolveGroup(
      signed,
      view,
      pinnedLists: _pinnedLists,
      conflictsWithKnownIdentity: _deviceIdentityConflicts,
      accountKeyConflicts: _groupAccountKeyConflicts,
      announces: _siblingAnnounces[signed.groupId] ?? const {},
    );
    _groupResolutions[signed.groupId] = resolution;
    // The owner's app notes when it first saw each listed device (the 24 hour
    // admin delay counts from there), however the list reached it: a message,
    // a record, a sync, or its own account.
    if (me != null && signed.ownerDeviceId == me.deviceId) {
      final now = _now().toUtc();
      for (final entry in signed.memberAccounts) {
        for (final cert in view.effectiveCerts(
          entry,
          confirmNewDevices: signed.confirmNewDevices,
          pins: _pinnedLists,
        )) {
          _deviceFirstSeenStore.putIfAbsent(
            '${signed.groupId}|${cert.deviceId}',
            () => now,
          );
        }
      }
    }
    return resolution.group;
  }

  /// What the last resolution of [groupId] found: devices ignored as
  /// unverified, devices waiting for approval, accounts without a usable
  /// device. For the group info screens.
  GroupResolution? groupAccountStatus(String groupId) {
    final cached = _groupResolutions[groupId];
    if (cached == null) return null;
    final conflict =
        _groupHistoryService?.loadedMembershipConflict(groupId) ?? false;
    if (cached.membershipConflict == conflict) return cached;
    return _groupResolutions[groupId] = cached.withMembershipConflict(conflict);
  }

  // Two signed branches can leave the displayed roster unchanged. Publish
  // that status transition without rebuilding on every repeated proof.
  void _publishMembershipConflict(String groupId) {
    final previous = _groupResolutions[groupId];
    if (!identical(previous, groupAccountStatus(groupId))) notifyListeners();
  }

  // An account id is a name anyone can claim. A contact with this id
  // and a different account key is not the account in this group.
  bool _groupAccountKeyConflicts(GroupAccountMember entry) =>
      _snapshot.contacts.any(
        (contact) =>
            contact.accountId == entry.accountId &&
            contact.accountKeyBase64 != null &&
            contact.accountKeyBase64 != entry.accountKeyBase64,
      );

  /// A device id this device already knows with other keys: a contact, or
  /// itself. A certificate claiming it is ignored, never merged (device ids
  /// are names anyone can claim).
  bool _deviceIdentityConflicts(String deviceId, DeviceCert cert) {
    final me = _snapshot.identity;
    if (me != null && me.deviceId == deviceId) {
      return me.publicKeyBase64 != cert.encryptionKeyBase64 ||
          me.signingPublicKeyBase64 != cert.signingKeyBase64;
    }
    final contact = _contactByDeviceId(deviceId);
    if (contact == null) return false;
    return contact.publicKeyBase64 != cert.encryptionKeyBase64 ||
        (contact.signingPublicKeyBase64 != null &&
            contact.signingPublicKeyBase64 != cert.signingKeyBase64);
  }

  // ---- Envelopes from devices not introduced yet ----------------------

  // Held envelopes are immutable. Weak keys keep repeated admissions
  // from re-encoding every retained envelope or retaining a previous vault.
  static final _parkedBytes = Expando<int>();
  static const Duration _siblingParkLifetime = Duration(hours: 24);
  static const Set<String> _siblingGatedKinds = {
    'group_message',
    'group_history',
    'group_file_part',
    'group_call_signal',
  };

  /// A group envelope from a device that is not a member yet, in a group with
  /// member accounts: it may be a sibling whose list is on its way.
  bool _isUnknownSibling(RelayEnvelope envelope) {
    if (!_siblingGatedKinds.contains(envelope.kind)) return false;
    final group = _groupById(envelope.conversationId);
    final me = _snapshot.identity;
    return group != null &&
        me != null &&
        group.memberAccounts.isNotEmpty &&
        group.localRemovedAt == null &&
        group.hasActiveMember(me.deviceId) &&
        !group.hasActiveMember(envelope.senderDeviceId) &&
        !group.removedDeviceIds.contains(envelope.senderDeviceId);
  }

  List<HeldEnvelope> _retainedSiblings(DateTime now, {HeldEnvelope? latest}) {
    final cutoff = now.subtract(_siblingParkLifetime);
    int size(HeldEnvelope entry) =>
        _parkedBytes[entry] ??= utf8.encode(entry.envelopeJson).length;
    final rows = [
      for (final entry in _snapshot.parkedSiblingEnvelopes)
        if (entry.receivedAt.isAfter(cutoff) &&
            entry.envelopeJson != latest?.envelopeJson &&
            entry.envelopeJson.isNotEmpty &&
            entry.envelopeJson.length <= GroupAdmissionQueue.envelopeBytes &&
            size(entry) <= GroupAdmissionQueue.envelopeBytes)
          entry,
      ?latest,
    ];
    return GroupAdmissionQueue.retain(rows, (row) => row.conversationId, size);
  }

  /// Keep whole frames in admission order. An envelope outside the per-item
  /// limit cannot displace an earlier one, even under a different group.
  bool _parkSiblingEnvelope(RelayEnvelope envelope, {bool lanIngress = false}) {
    final encoded = jsonEncode(envelope.toJson());
    if (encoded.length > GroupAdmissionQueue.envelopeBytes) return false;
    final size = utf8.encode(encoded).length;
    if (size > GroupAdmissionQueue.envelopeBytes) return false;
    final now = _now().toUtc();
    final latest = HeldEnvelope(
      senderDeviceId: envelope.senderDeviceId,
      conversationId: envelope.conversationId,
      envelopeJson: encoded,
      receivedAt: now,
      lanIngress: lanIngress,
    );
    _parkedBytes[latest] = size;
    _snapshot = _snapshot.copyWith(
      parkedSiblingEnvelopes: _retainedSiblings(now, latest: latest),
    );
    return true;
  }

  @visibleForTesting
  bool isUnknownSiblingForTesting(RelayEnvelope envelope) =>
      _isUnknownSibling(envelope);

  @visibleForTesting
  bool parkSiblingEnvelopeForTesting(
    RelayEnvelope envelope, {
    bool lanIngress = false,
  }) => _parkSiblingEnvelope(envelope, lanIngress: lanIngress);

  @visibleForTesting
  List<HeldEnvelope> get parkedSiblingEnvelopesForTesting =>
      _snapshot.parkedSiblingEnvelopes;

  @visibleForTesting
  int get groupAccountStateSizeForTesting =>
      _pendingUpgrades.length +
      _siblingAnnounces.length +
      _siblingAnnounceAt.length +
      _deviceListViews.length +
      _announcedFor.length;

  @visibleForTesting
  Future<void> handleGroupDevicesForTesting(
    String groupId,
    String senderDeviceId,
    Map<String, dynamic> message,
  ) async {
    final group = _groupById(groupId);
    final sender = _contactByDeviceId(senderDeviceId);
    if (group == null || sender == null) return;
    await _handleGroupDevices(group, sender, message);
  }

  @visibleForTesting
  Future<void> runOwnerWriterForTesting(
    String groupId, {
    Future<void> Function()? beforePendingRead,
  }) => _runOwnerWriter(groupId, beforePendingRead: beforePendingRead);

  @visibleForTesting
  Future<GroupRecord?> currentSignedGroupForTesting(String groupId) async =>
      (await _groupHistory.currentMembership(groupId))?.group;

  @visibleForTesting
  Future<void> runDeputyForTesting(String groupId) => _runDeputy(groupId);

  @visibleForTesting
  Future<bool> hasMembershipConflictForTesting(String groupId) =>
      _groupHistory.hasConflict(groupId);

  @visibleForTesting
  bool mergeDueForTesting(String groupId) => _mergeDue(groupId);

  @visibleForTesting
  Future<void> sendGroupLeaveForTesting(GroupRecord group) =>
      _sendGroupLeave(group);

  @visibleForTesting
  Future<void> recordDepartureForTesting(
    String groupId,
    String deviceId,
    Future<void> Function() afterGrant,
  ) => _recordDeparture(
    _requireGroup(groupId),
    deviceId,
    _now().toUtc(),
    afterGrant: afterGrant,
  );

  @visibleForTesting
  Future<GroupRecord> commitGroupChangeForTesting(GroupRecord candidate) =>
      _commitGroupChange(candidate);

  @visibleForTesting
  void replaySiblingParkedForTesting(String groupId) =>
      _replaySiblingParked(groupId);

  @visibleForTesting
  Future<void> settleSiblingReplaysForTesting() async {
    while (_replayingSiblings.isNotEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  @visibleForTesting
  int pendingUpgradeCountForTesting(String groupId) =>
      _pendingUpgrades[groupId]?.length ?? 0;

  @visibleForTesting
  void notePendingUpgradeForTesting(
    String groupId,
    AccountUpgrade upgrade,
    AccountDeviceList list,
    DateTime at,
  ) {
    _pendingUpgrades.putIfAbsent(groupId, () => {})[upgrade.deviceId] = (
      upgrade,
      list,
      at,
    );
  }

  @visibleForTesting
  void expireGroupAccountStateForTesting() => _expireGroupAccountState();

  @visibleForTesting
  void noteSiblingAnnounceForTesting(
    String groupId,
    GroupMemberProfile profile,
    DateTime at,
  ) {
    _siblingAnnounces.putIfAbsent(groupId, () => {})[profile.deviceId] =
        profile;
    _siblingAnnounceAt['$groupId|${profile.deviceId}'] = at;
  }

  /// Announced profiles per group are few, and one account takes at most as
  /// many slots as it can have devices (a hostile account cannot crowd the
  /// others out).
  static const int _maxAnnouncesPerGroup = 64;
  static const int _maxAnnouncesPerAccount = maxAccountDevices;

  bool _announceRoom(
    Map<String, GroupMemberProfile> held,
    GroupMemberProfile profile,
  ) =>
      held.containsKey(profile.deviceId) ||
      (held.length < _maxAnnouncesPerGroup &&
          held.values.where((p) => p.accountId == profile.accountId).length <
              _maxAnnouncesPerAccount);

  void _resumeSiblingAfterFlight(String id) {
    final waiting = _siblingReplay.waiting.remove(id);
    if (waiting == null) return;
    for (final groupId in waiting) {
      _replaySiblingParked(groupId);
    }
  }

  /// Replay only after the sender has joined the current membership.
  /// Coalesce arrivals during dispatch and wake contention on release.
  void _replaySiblingParked(String groupId) {
    final session = _contactApprovalOwner;
    if (_disposed || session == null) return;
    if (!_replayingSiblings.add(groupId)) {
      _siblingReplay.requested.add(groupId);
      return;
    }
    bool current() => !_disposed && identical(session, _contactApprovalOwner);
    void waitFor(String id) {
      if (_inFlightEnvelopeIds.contains(id)) {
        (_siblingReplay.waiting[id] ??= {}).add(groupId);
      } else {
        // The competing dispatch already released its ID during the await.
        _siblingReplay.requested.add(groupId);
      }
    }

    // A concurrent save must still see unprocessed frames. Only retire the
    // exact objects completed here, never a copy re-parked in the meantime.
    unawaited(() async {
      try {
        final retired = Set<HeldEnvelope>.identity();
        final pending = _snapshot.parkedSiblingEnvelopes;
        var source = pending;
        final cutoff = _now().toUtc().subtract(_siblingParkLifetime);
        Set<HeldEnvelope>? live;
        for (final entry in pending) {
          if (!current()) return;
          if (!entry.receivedAt.isAfter(cutoff)) {
            retired.add(entry);
            continue;
          }
          if (entry.conversationId != groupId) continue;
          if (!identical(source, _snapshot.parkedSiblingEnvelopes)) {
            source = _snapshot.parkedSiblingEnvelopes;
            live = Set<HeldEnvelope>.identity()..addAll(source);
          }
          if (live != null && !live.contains(entry)) continue;
          final group = _groupById(groupId);
          final me = identity;
          if (group == null || me == null) continue;
          final canRead =
              group.hasActiveMember(me.deviceId) &&
              group.hasActiveMember(entry.senderDeviceId);
          final removed =
              group.localRemovedAt != null ||
              group.isDissolved ||
              group.removedDeviceIds.contains(entry.senderDeviceId);
          RelayEnvelope? envelope;
          if (canRead && !removed) {
            try {
              envelope = RelayEnvelope.fromJson(
                jsonDecode(entry.envelopeJson) as Map<String, dynamic>,
              );
            } catch (_) {
              retired.add(entry);
              continue;
            }
          }
          final action = GroupAdmissionQueue.replay(
            member: canRead,
            removed: removed,
            aligned:
                envelope == null ||
                (envelope.senderDeviceId == entry.senderDeviceId &&
                    envelope.recipientDeviceId == me.deviceId &&
                    envelope.conversationId == groupId &&
                    _siblingGatedKinds.contains(envelope.kind)),
            busy:
                envelope != null &&
                _inFlightEnvelopeIds.contains(envelope.messageId),
          );
          switch (action) {
            case SiblingReplayAction.discard:
              retired.add(entry);
              continue;
            case SiblingReplayAction.park:
              continue;
            case SiblingReplayAction.wait:
              waitFor(envelope!.messageId);
              continue;
            case SiblingReplayAction.dispatch:
              break;
          }
          if (envelope == null || !current()) continue;
          try {
            final result = await _processEnvelopeBatch(
              [envelope],
              ingressKind: entry.lanIngress
                  ? PeerRouteKind.lan
                  : PeerRouteKind.relay,
              route: entry.lanIngress ? MessageRoute.lanDirect : null,
              failOnProcessingError: true,
            );
            if (!current()) return;
            if (result.contended) {
              waitFor(envelope.messageId);
            } else {
              retired.add(entry);
            }
          } catch (_) {
            // A failed publication or nested save retains the durable row.
            // Independent messages in this group still get their turns.
            continue;
          }
        }
        if (!current() || retired.isEmpty) return;
        _snapshot = _snapshot.copyWith(
          parkedSiblingEnvelopes: [
            for (final entry in _snapshot.parkedSiblingEnvelopes)
              if (!retired.contains(entry)) entry,
          ],
        );
        await _saveSnapshotSilently(notify: false);
      } catch (error) {
        if (current()) appendDebugLog('Sibling replay interrupted: $error');
      } finally {
        if (current()) {
          _replayingSiblings.remove(groupId);
          if (_siblingReplay.requested.remove(groupId)) {
            _replaySiblingParked(groupId);
          }
        }
      }
    }());
  }

  // ---- Wire -----------------------------------------------------------

  bool _sameGroupProfileIdentity(
    GroupMemberProfile first,
    GroupMemberProfile second,
  ) =>
      first.deviceId == second.deviceId &&
      first.accountId == second.accountId &&
      first.publicKeyBase64 == second.publicKeyBase64 &&
      first.signingPublicKeyBase64 == second.signingPublicKeyBase64 &&
      first.irohEndpointId == second.irohEndpointId;

  /// History control traffic can be needed to resolve a fork or a missing
  /// proof. Even then an account group may only use the admitted identity.
  /// Departures use the direct parent proofs instead of the active roster.
  bool _matchesGroupContact(
    GroupRecord group,
    GroupMemberProfile? profile,
    ContactRecord contact,
  ) {
    if (group.memberAccounts.isEmpty ||
        (profile != null &&
            GroupAuthorityCore.matchesRecipient(
              contact,
              device: profile.deviceId,
              account: profile.accountId,
              encryption: profile.publicKeyBase64,
              signer: profile.signingPublicKeyBase64,
              endpoint: profile.irohEndpointId,
            ))) {
      return true;
    }
    return !group.hasActiveMember(contact.deviceId);
  }

  /// A local contact can supply fresh routes and display metadata. It
  /// cannot replace the identity signed for an existing account group.
  GroupMemberProfile _refreshGroupContact(
    GroupRecord group,
    ContactRecord contact,
    GroupMemberProfile? prior,
  ) {
    final next = _retainMissingGroupTransportIdentity(
      _groupProfileForContact(contact),
      prior,
    );
    if (prior != null &&
        group.memberAccounts.isNotEmpty &&
        !_sameGroupProfileIdentity(prior, next)) {
      return prior;
    }
    return next;
  }

  /// The membership fields two copies of a group record must share (the
  /// wire copy and the one the signed proof carries). Member profiles may
  /// differ in routes and addresses (a profile-only refresh), never in the
  /// keys a record pins.
  bool _sameSignedMembership(GroupRecord a, GroupRecord b) {
    bool sameIds(Iterable<String> x, Iterable<String> y) {
      final left = x.toSet();
      final right = y.toSet();
      return left.length == right.length && left.containsAll(right);
    }

    if (a.groupId != b.groupId ||
        a.title != b.title ||
        a.ownerDeviceId != b.ownerDeviceId ||
        a.membershipVersion != b.membershipVersion ||
        a.confirmNewDevices != b.confirmNewDevices ||
        a.dissolvedAt != b.dissolvedAt ||
        !sameIds(a.memberDeviceIds, b.memberDeviceIds) ||
        !sameIds(a.removedDeviceIds, b.removedDeviceIds) ||
        !sameIds(a.adminDeviceIds, b.adminDeviceIds) ||
        !sameIds(a.moderatorDeviceIds, b.moderatorDeviceIds) ||
        a.memberAccounts.length != b.memberAccounts.length) {
      return false;
    }
    for (var i = 0; i < a.memberAccounts.length; i++) {
      if (canonicalGroupJson(a.memberAccounts[i].toJson()) !=
          canonicalGroupJson(b.memberAccounts[i].toJson())) {
        return false;
      }
    }
    for (final profile in a.memberProfiles) {
      final other = b.memberProfileFor(profile.deviceId);
      if (other == null || !_sameGroupProfileIdentity(profile, other)) {
        return false;
      }
    }
    return a.memberProfiles.length == b.memberProfiles.length;
  }

  /// The wire copy carries the signed admission boundaries and former
  /// profiles. Current contacts can refresh only participating members.
  GroupRecord _signedDeliveryView(GroupRecord group, GroupRecord? signed) {
    if (signed == null) return group;
    if (signed.removedDeviceIds.isEmpty &&
        !signed.isDissolved &&
        signed.memberAccounts.isEmpty) {
      return group;
    }
    final former = signed.removedDeviceIds.toSet();
    final current = {
      for (final profile in group.memberProfiles)
        if (!signed.isDissolved && !former.contains(profile.deviceId))
          profile.deviceId: profile,
    };
    return group.copyWith(
      memberAccounts: signed.memberAccounts,
      memberProfiles: [
        for (final profile in signed.memberProfiles)
          if (current[profile.deviceId] case final live?
              when _sameGroupProfileIdentity(profile, live))
            live
          else
            profile,
      ],
    );
  }

  /// The pinned lists of [group], to travel beside its signed record.
  List<Map<String, Object?>> _listsPayloadFor(GroupRecord group) => [
    for (final entry in group.memberAccounts.take(maxGroupAccounts))
      if (_pinnedLists.get(entry.listDigest) case final list?) list.toJson(),
  ];

  List<AccountDeviceList> _parseLists(Object? raw) {
    if (raw is! List || raw.length > _maxListsPerMessage) return const [];
    return [for (final entry in raw) ?AccountDeviceList.fromJson(entry)];
  }

  /// Whether this device is one of the effective devices of an account the
  /// signed [record] admits, given [lists] (not yet trusted for anything
  /// else): a sibling the projection does not name.
  Future<bool> _isEffectiveSibling(
    GroupRecord record,
    List<AccountDeviceList> lists,
  ) async {
    final me = _snapshot.identity;
    final pins = _pinnedLists;
    final session = _contactApprovalOwner;
    if (me == null || session == null) return false;
    for (final entry in record.memberAccounts) {
      if (entry.accountId != me.accountId ||
          entry.accountKeyBase64 != me.accountKeyPublicBase64) {
        continue;
      }
      for (final list in lists) {
        if (list.accountId != entry.accountId ||
            deviceListDigest(list) != entry.listDigest) {
          continue;
        }
        final digest = pins.put(list);
        if (!pins.isVerified(digest, entry.accountKeyBase64)) {
          final valid = await list.verify(entry.accountKeyBase64);
          if (_disposed ||
              !identical(session, _contactApprovalOwner) ||
              !identical(me, identity) ||
              !identical(pins, _pinnedLists)) {
            return false;
          }
          if (!valid) continue;
          pins.markVerified(digest, entry.accountKeyBase64);
        }
        final cert = list.deviceFor(me.deviceId);
        if (cert != null &&
            !_deviceIdentityConflicts(me.deviceId, cert) &&
            !list.revoked.containsKey(me.deviceId) &&
            !entry.excludedDeviceIds.contains(me.deviceId) &&
            (!record.confirmNewDevices ||
                entry.approvedDeviceIds.contains(me.deviceId))) {
          return true;
        }
      }
    }
    return false;
  }

  /// A `devices` message of a group member: its account's lists (checked
  /// against the key the signed record holds, never one in the message),
  /// cutoffs for revoked devices, its own profile, and an upgrade proof of a
  /// device-only member.
  Future<void> _handleGroupDevices(
    GroupRecord group,
    ContactRecord sender,
    Map<String, dynamic> message,
  ) async {
    final lists = _parseLists(message['lists']);
    final view = _viewOf(group.groupId);
    var changed = false;
    final newDevices = <String>{};
    for (final list in lists) {
      GroupAccountMember? entry;
      for (final candidate in group.memberAccounts) {
        if (candidate.accountId == list.accountId) entry = candidate;
      }
      if (entry == null) continue;
      final digest = _pinnedLists.put(list);
      if (!_pinnedLists.isVerified(digest, entry.accountKeyBase64)) {
        if (!await list.verify(entry.accountKeyBase64)) continue;
        _pinnedLists.markVerified(digest, entry.accountKeyBase64);
      }
      // The group may have changed while the signature was checked.
      final fresh = _groupById(group.groupId);
      if (_disposed ||
          fresh == null ||
          !fresh.memberAccounts.any(
            (held) =>
                held.accountId == entry!.accountId &&
                held.accountKeyBase64 == entry.accountKeyBase64,
          )) {
        return;
      }
      final before = view.current(list.accountId)?.devices.length;
      if (view.offerVerified(list, accountKey: entry.accountKeyBase64)) {
        changed = true;
        for (final cert in list.devices) {
          if (!group.hasActiveMember(cert.deviceId)) {
            newDevices.add(cert.deviceId);
            _deviceFirstSeen.putIfAbsent(
              '${group.groupId}|${cert.deviceId}',
              () => _now().toUtc(),
            );
          }
        }
      }
      if (before == null) changed = true;
    }
    final cutoffs = message['cutoffs'];
    if (cutoffs is List && cutoffs.length <= _maxCutoffsPerMessage) {
      for (final raw in cutoffs) {
        final cutoff = AccountCutoff.fromJson(raw);
        if (cutoff != null && await view.offerCutoff(cutoff)) changed = true;
      }
    }
    final announcedIds = <String>{};
    final announce = message['announce'];
    if (announce is Map<String, dynamic>) {
      try {
        final profile = GroupMemberProfile.fromJson(announce);
        if (profile.deviceId == sender.deviceId &&
            profile.accountId == sender.accountId) {
          final held = _siblingAnnounces.putIfAbsent(group.groupId, () => {});
          if (_announceRoom(held, profile) &&
              canonicalGroupJson(held[profile.deviceId]?.toJson()) !=
                  canonicalGroupJson(profile.toJson())) {
            held[profile.deviceId] = profile;
            _siblingAnnounceAt['${group.groupId}|${profile.deviceId}'] = _now()
                .toUtc();
            changed = true;
            announcedIds.add(profile.deviceId);
          }
        }
      } catch (_) {}
    }
    // Routes an effective device knows for its account's other devices.
    final siblings = message['siblings'];
    if (siblings is List && siblings.length <= 8) {
      final held = _siblingAnnounces.putIfAbsent(group.groupId, () => {});
      for (final raw in siblings) {
        if (raw is! Map<String, dynamic>) continue;
        try {
          final profile = GroupMemberProfile.fromJson(raw);
          final cert = view.certFor(sender.accountId, profile.deviceId);
          if (profile.accountId != sender.accountId ||
              profile.deviceId == sender.deviceId ||
              cert == null ||
              held.containsKey(profile.deviceId) ||
              !_announceRoom(held, profile)) {
            continue;
          }
          final merged = profileFromCert(cert, announced: profile);
          if (merged != null && merged.routeHints.isNotEmpty) {
            held[profile.deviceId] = merged;
            _siblingAnnounceAt['${group.groupId}|${profile.deviceId}'] = _now()
                .toUtc();
            changed = true;
            announcedIds.add(profile.deviceId);
          }
        } catch (_) {}
      }
    }
    final upgrade = AccountUpgrade.fromJson(message['upgrade']);
    if (upgrade != null && upgrade.deviceId == sender.deviceId) {
      final pending = _pendingUpgrades.putIfAbsent(group.groupId, () => {});
      final list = lists.where((l) => l.accountId == upgrade.accountId);
      if ((pending.length < 16 || pending.containsKey(upgrade.deviceId)) &&
          list.isNotEmpty) {
        pending[upgrade.deviceId] = (upgrade, list.first, _now().toUtc());
        changed = true;
      }
    }
    if (!changed || _disposed) return;
    final fresh = _groupById(group.groupId);
    if (fresh == null) return;
    _upsertGroup(fresh);
    _persistPinnedLists();
    await _persist('Updated the devices of ${fresh.title}.');
    _replaySiblingParked(group.groupId);
    // My own account's new device learns the group from me.
    final me = _snapshot.identity;
    final mine = [
      for (final id in newDevices)
        if (me != null &&
            _groupById(group.groupId)?.memberProfileFor(id)?.accountId ==
                me.accountId)
          id,
    ];
    if (mine.isNotEmpty) {
      unawaited(
        _sendGroupMembershipUpdate(
          _groupById(group.groupId)!,
          targetDeviceIds: mine,
          reason: 'new-device',
        ).catchError((Object _) {}),
      );
    }
    // A device whose routes are now known gets the group it belongs to from
    // the owner (the record named it before anyone could reach it).
    final owner = _snapshot.identity;
    final current = _groupById(group.groupId);
    if (announcedIds.isNotEmpty &&
        owner != null &&
        current != null &&
        current.ownerDeviceId == owner.deviceId) {
      final targets = [
        for (final id in announcedIds)
          if (current.hasActiveMember(id) && id != owner.deviceId) id,
      ];
      if (targets.isNotEmpty) {
        unawaited(
          _sendGroupMembershipUpdate(
            current,
            targetDeviceIds: targets,
            reason: 'new-device',
          ).catchError((Object _) {}),
        );
      }
    }
    _scheduleOwnerWriter(group.groupId);
  }

  // ---- Joining a group that already has account members ----------------

  static const int _maxPendingJoins = GroupPullDescriptor.limit;
  static const Duration _pendingJoinLifetime = Duration(hours: 24);

  /// An unfinished invitation is only a way to ask its original sender
  /// for signed history. It never appears in the stored or visible roster.
  GroupRecord? _groupOrPending(String groupId) {
    final stored = _groupById(groupId);
    if (stored != null) return stored;
    final join = _pendingJoins[groupId];
    return join != null && _joinCurrent(join) ? join.group : null;
  }

  GroupRecord _requireGroupOrPending(String groupId) {
    final group = _groupOrPending(groupId);
    if (group == null) throw ArgumentError('Group not found.');
    return group;
  }

  /// A new group in accounts mode arrives as the head of a history this
  /// device has not got. It is believed only once the signed records back to
  /// the owner's root, pulled from the sender, verify and name this device.
  /// Returns whether the proof was accepted at once.
  Future<bool> _joinAccountsGroup(
    GroupRecord incoming,
    String proof,
    List<AccountDeviceList> lists,
    ContactRecord sender,
    bool meListed, {
    Object? root,
  }) async {
    if (root != null &&
        (root is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(root))) {
      return false;
    }
    final me = _snapshot.identity;
    final session = _contactApprovalOwner;
    final owner = incoming.memberProfileFor(incoming.ownerDeviceId);
    final senderProfile = incoming.memberProfileFor(sender.deviceId);
    if (_disposed ||
        me == null ||
        session == null ||
        owner?.signingPublicKeyBase64 == null ||
        senderProfile == null ||
        senderProfile.publicKeyBase64 != sender.publicKeyBase64 ||
        senderProfile.signingPublicKeyBase64 != sender.signingPublicKeyBase64 ||
        incoming.removedDeviceIds.contains(me.deviceId) ||
        incoming.isDissolved) {
      return false;
    }
    final id = incoming.groupId;
    final history = _groupHistory;
    final now = _now().toUtc();
    final mine = _groupProfileForIdentity(me);
    final join = _GroupJoin(
      group: meListed && !incoming.memberDeviceIds.contains(me.deviceId)
          ? incoming.copyWith(siblingProfiles: [mine])
          : incoming,
      sender: sender,
      at: now,
      proofId: GroupHistoryEvent.decode(proof).eventId,
      root: root as String?,
      recipient: mine,
      accountKey: me.accountKeyPublicBase64,
      session: session,
      history: history,
    );
    if (!_joinAuthorized(join)) return false;
    for (final stale in _pendingJoins.values.toList()) {
      if (!_joinAuthorized(stale)) _dropJoin(stale);
    }
    if (_pendingJoins.length >= _maxPendingJoins &&
        !_pendingJoins.containsKey(id)) {
      _dropJoin(_pendingJoins.values.first);
    }
    final replaced = _pendingJoins[id];
    if (replaced != null) _dropJoin(replaced);
    _pendingJoins[id] = join;
    history.hintOwner(id, owner!);
    GroupMembershipImport? result;
    try {
      result = await history.importMembership(
        id,
        proof,
        deviceLists: lists,
        invitation: (
          root: join.root,
          check: () {
            if (!_joinCurrent(join)) {
              throw StateError('The group invitation changed.');
            }
          },
        ),
      );
    } on StateError {
      // Missing earlier records: pulled below.
    } catch (error) {
      appendDebugLog('Group invitation not accepted: $error');
      _dropJoin(join);
      return false;
    }
    if (!_joinCurrent(join)) {
      _dropJoin(join);
      return false;
    }
    if (result == GroupMembershipImport.accepted ||
        result == GroupMembershipImport.duplicate) {
      return _finishPendingJoin(join, direct: true);
    }
    // The incoming message may be marked seen after this call. Store the
    // pending proof and exact bindings first, so an interrupted request
    // never depends on the inviter repeating the original envelope.
    final pull = GroupPullDescriptor.read(<String, dynamic>{
      'v': 1,
      'group': id,
      'version': incoming.membershipVersion,
      'at': join.at.microsecondsSinceEpoch,
      'proof': join.proofId,
      'root': ?join.root,
      'owner': owner.deviceId,
      'ownerAccount': owner.accountId,
      'ownerKey': owner.publicKeyBase64,
      'ownerSigning': owner.signingPublicKeyBase64,
      'ownerIroh': ?owner.irohEndpointId,
      'issuer': sender.deviceId,
      'issuerAccount': sender.accountId,
      'issuerKey': sender.publicKeyBase64,
      'issuerSigning': ?sender.signingPublicKeyBase64,
      'pairing': ?sender.pairingRequestId,
      'recipient': mine.deviceId,
      'recipientAccount': mine.accountId,
      'recipientKey': mine.publicKeyBase64,
      'recipientSigning': ?mine.signingPublicKeyBase64,
      'recipientAccountKey': ?join.accountKey,
    });
    if (pull == null) {
      _dropJoin(join);
      return false;
    }
    _snapshot = _snapshot.copyWith(
      pendingGroupPulls: [..._snapshot.pendingGroupPulls, pull],
    );
    try {
      await _saveSnapshotSilently(notify: false);
    } catch (_) {
      _dropJoin(join);
      rethrow;
    }
    if (!_joinCurrent(join)) {
      _dropJoin(join);
      return false;
    }
    join.needsPull = true;
    _startJoin(join);
    return false;
  }

  /// Restore only the route to the original issuer. All addresses are
  /// looked up again. No peer, group title or policy comes from this row.
  void _restoreGroupPulls() {
    final session = _contactApprovalOwner;
    final me = identity;
    final rows = _snapshot.pendingGroupPulls;
    if (session == null || me == null || rows.isEmpty) return;
    final retained = <Map<String, dynamic>>[];
    final mine = _groupProfileForIdentity(me);
    for (final row in GroupPullDescriptor.decode(rows)) {
      final id = row['group'] as String;
      final sender = _contactByDeviceId(row['issuer'] as String);
      if (_groupById(id) != null ||
          sender == null ||
          sender.accountId != row['issuerAccount'] ||
          sender.publicKeyBase64 != row['issuerKey'] ||
          sender.signingPublicKeyBase64 != row['issuerSigning'] ||
          sender.pairingRequestId != row['pairing'] ||
          row['recipient'] != mine.deviceId ||
          row['recipientAccount'] != mine.accountId ||
          row['recipientKey'] != mine.publicKeyBase64 ||
          row['recipientSigning'] != mine.signingPublicKeyBase64 ||
          row['recipientAccountKey'] != me.accountKeyPublicBase64) {
        continue;
      }
      final at = DateTime.fromMicrosecondsSinceEpoch(
        row['at'] as int,
        isUtc: true,
      );
      final age = _now().toUtc().difference(at);
      if (age.isNegative || age > _pendingJoinLifetime) continue;
      final knownOwner = _contactByDeviceId(row['owner'] as String);
      // Older descriptors omitted this pinned identity component. Only a
      // contact with the same original account and keys can supply it.
      final previousEndpoint = knownOwner != null &&
              knownOwner.accountId == row['ownerAccount'] &&
              knownOwner.publicKeyBase64 == row['ownerKey'] &&
              knownOwner.signingPublicKeyBase64 == row['ownerSigning']
          ? knownOwner.irohEndpointId
          : null;
      final owner = GroupMemberProfile(
        accountId: row['ownerAccount'] as String,
        deviceId: row['owner'] as String,
        displayName: '',
        bio: '',
        relayCapable: false,
        publicKeyBase64: row['ownerKey'] as String,
        signingPublicKeyBase64: row['ownerSigning'] as String,
        irohEndpointId: row['ownerIroh'] as String? ?? previousEndpoint,
        routeHints: const [],
      );
      final history = _groupHistory;
      final join =
          _GroupJoin(
              group: GroupRecord(
                groupId: id,
                title: '',
                ownerDeviceId: owner.deviceId,
                adminDeviceIds: const [],
                memberDeviceIds: [sender.deviceId, mine.deviceId],
                removedDeviceIds: const [],
                suppressedDeviceIds: [
                  if (owner.deviceId != sender.deviceId) owner.deviceId,
                ],
                memberProfiles: [_groupProfileForContact(sender), mine],
                membershipVersion: row['version'] as int,
                createdAt: at,
                updatedAt: at,
              ),
              sender: sender,
              at: at,
              proofId: row['proof'] as String,
              root: row['root'] as String?,
              recipient: mine,
              accountKey: me.accountKeyPublicBase64,
              session: session,
              history: history,
            )
            ..needsPull = true
            ..recovering = true;
      if (!_joinAuthorized(join)) continue;
      retained.add(row);
      _pendingJoins[id] = join;
      history.hintOwner(id, owner);
    }
    if (retained.length != rows.length) {
      _snapshot = _snapshot.copyWith(pendingGroupPulls: retained);
    }
  }

  bool _joinAuthorized(_GroupJoin join) {
    final live = _contactByDeviceId(join.sender.deviceId);
    final me = identity;
    final age = _now().toUtc().difference(join.at);
    return !_disposed &&
        identical(join.session, _contactApprovalOwner) &&
        identical(join.history, _groupHistoryService) &&
        _groupById(join.group.groupId) == null &&
        !age.isNegative &&
        age <= _pendingJoinLifetime &&
        me != null &&
        me.deviceId == join.recipient.deviceId &&
        me.accountId == join.recipient.accountId &&
        me.publicKeyBase64 == join.recipient.publicKeyBase64 &&
        me.signingPublicKeyBase64 == join.recipient.signingPublicKeyBase64 &&
        me.accountKeyPublicBase64 == join.accountKey &&
        accountDevices?.revoked.containsKey(me.deviceId) != true &&
        live != null &&
        live.canSendOutbound &&
        !live.isArchived &&
        live.accountId == join.sender.accountId &&
        live.pairingRequestId == join.sender.pairingRequestId &&
        MessengerController._sameKeys(live, join.sender);
  }

  bool _joinCurrent(_GroupJoin join) =>
      identical(_pendingJoins[join.group.groupId], join) &&
      _joinAuthorized(join);

  void _clearPendingJoins() {
    for (final invite in _pendingJoins.values) {
      invite.history.dropOwnerHint(invite.group.groupId);
    }
    _pendingJoins.clear();
    _joining.clear();
  }

  void _dropJoin(_GroupJoin join) {
    final id = join.group.groupId;
    if (!identical(_pendingJoins[id], join)) return;
    _pendingJoins.remove(id);
    join.history.dropOwnerHint(id);
    if (_snapshot.pendingGroupPulls.any((row) => row['group'] == id)) {
      _snapshot = _snapshot.copyWith(
        pendingGroupPulls: [
          for (final row in _snapshot.pendingGroupPulls)
            if (row['group'] != id) row,
        ],
      );
    }
  }

  /// A route change closes the old wire, even when the carrier had already
  /// accepted a request. Resume each live invitation once after the old
  /// pull unwinds, using the journal cursor and a fresh correlation ID.
  void _resumePendingJoins() {
    if (_disposed || !conestActive || _pendingJoins.isEmpty) return;
    for (final join in _pendingJoins.values.toList()) {
      if (!_joinCurrent(join)) {
        _dropJoin(join);
        continue;
      }
      if (!join.needsPull) continue;
      final active = _joining[join.group.groupId];
      if (active == null) {
        _startJoin(join);
      } else if (identical(join, active)) {
        join.resumeRequested = true;
      }
    }
  }

  void _startJoin(_GroupJoin join) {
    unawaited(
      _runPendingJoin(join).catchError((Object error) {
        appendDebugLog('Joining a group waits: $error');
      }),
    );
  }

  Future<void> _runPendingJoin(_GroupJoin join) async {
    final id = join.group.groupId;
    if (!_joinCurrent(join) ||
        _joining.containsKey(id) ||
        (!join.recovering && _networkCostClass == NetworkCostClass.offline)) {
      return;
    }
    join.resumeRequested = false;
    _joining[id] = join;
    try {
      if (join.recovering) {
        // The journal may already contain the complete verified chain
        // after a crash between its last append and the vault publication.
        await _finishPendingJoin(join, probe: true);
        join.recovering = false;
        if (!_joinCurrent(join) ||
            _networkCostClass == NetworkCostClass.offline) {
          return;
        }
      }
      await join.history.pullMembership(
        id,
        join.sender.deviceId,
        root: join.root,
        current: () => _joinCurrent(join),
      );
      if (_joinCurrent(join)) await _finishPendingJoin(join);
    } on FormatException {
      // Invalid proofs need a new authenticated invitation. A route event
      // alone can never rehabilitate a conflicting original root.
      _dropJoin(join);
      rethrow;
    } finally {
      // The old pull cannot finish a replacement invitation or release a
      // new profile's writer. Start its successor once this pull unwinds.
      if (identical(_joining[id], join)) {
        _joining.remove(id);
        final next = _pendingJoins[id];
        if (next != null &&
            next.needsPull &&
            (!identical(next, join) || next.resumeRequested)) {
          _startJoin(next);
        }
      }
    }
  }

  Future<bool> _finishPendingJoin(
    _GroupJoin join, {
    bool direct = false,
    bool probe = false,
  }) async {
    final id = join.group.groupId;
    if (!_joinCurrent(join)) return false;
    GroupRecord? stored;
    var immediate = false;
    await join.history.visitInvitation(
      id,
      join.proofId,
      join.root,
      join.sender.deviceId,
      join.recipient,
      join.accountKey,
      (head) {
        if (!_joinCurrent(join)) return;
        if (direct && head.id == join.proofId) {
          immediate = true;
          return;
        }
        // Keep contact routes only when the signed device binding agrees.
        final signed = head.group;
        final profiles = [
          for (final profile in signed.memberProfiles)
            if (join.group.memberProfileFor(profile.deviceId) case final known?
                when known.accountId == profile.accountId &&
                    known.publicKeyBase64 == profile.publicKeyBase64 &&
                    known.signingPublicKeyBase64 ==
                        profile.signingPublicKeyBase64 &&
                    known.irohEndpointId == profile.irohEndpointId)
              known
            else
              profile,
        ];
        final accepted = GroupRecord.fromJson(
          signed.copyWith(memberProfiles: profiles).toJson(),
        );
        for (final entry in accepted.memberAccounts) {
          if (_pinnedLists.get(entry.listDigest) != null) {
            _pinnedLists.markVerified(entry.listDigest, entry.accountKeyBase64);
          }
        }
        _dropJoin(join);
        _upsertGroup(accepted);
        stored = _groupById(id)!;
        _ensureGroupConversation(stored!);
        _persistPinnedLists();
      },
    );
    if (stored == null) {
      if (probe) return false;
      final current = _joinCurrent(join);
      _dropJoin(join);
      return immediate && current;
    }
    if (!identical(join.session, _contactApprovalOwner) ||
        !identical(stored, _groupById(id))) {
      return false;
    }
    await _persist('Joined group ${stored!.title}.');
    if (identical(join.session, _contactApprovalOwner)) {
      _scheduleOwnerWriter(id);
      _scheduleGroupHistorySync(id, join.sender.deviceId);
    }
    return false;
  }

  /// For a group with member accounts, the stored group follows the signed
  /// membership head: a record that could not be taken when it arrived (it
  /// needed earlier records or lists) is adopted once catch-up has brought
  /// them. Only a head that is newer than what is stored, and only through the
  /// verified history; groups without accounts are left to the old path.
  Future<void> _adoptMembershipHead(String groupId) async {
    final stored = _groupById(groupId);
    final session = _contactApprovalOwner;
    if (_disposed ||
        session == null ||
        stored == null ||
        stored.localRemovedAt != null) {
      return;
    }
    final history = _groupHistory;
    bool current() =>
        !_disposed &&
        identical(session, _contactApprovalOwner) &&
        identical(history, _groupHistoryService) &&
        identical(stored, _groupById(groupId));
    final publication = await history.membershipPublication(groupId);
    if (!current()) return;
    if (publication == null) {
      // A fork: the owner's app resolves it.
      if (await history.hasConflict(groupId) && current()) {
        _scheduleOwnerWriter(groupId);
      }
      return;
    }
    if (!publication.current()) return;
    final signed = publication.head.group;
    if (signed.membershipVersion <= stored.membershipVersion ||
        (signed.memberAccounts.isEmpty && stored.memberAccounts.isEmpty)) {
      return;
    }
    // The signed journal and projection live on different stores. Restore
    // missing delivery obligations only for our own immediate successor,
    // with an exact signed predecessor. A former member must never receive
    // a later roster or one from a different branch.
    final head = publication.head;
    final me = identity;
    final removed = stored.activeMemberDeviceIds
        .where(signed.removedDeviceIds.contains)
        .toSet();
    var recover = false;
    if (removed.isNotEmpty &&
        me != null &&
        me.deviceId == stored.ownerDeviceId &&
        me.deviceId == signed.ownerDeviceId &&
        me.deviceId == head.proof.authorDeviceId &&
        me.accountId == head.proof.authorAccountId &&
        me.signingPublicKeyBase64 == head.proof.signingPublicKeyBase64 &&
        head.parents.length == 1 &&
        signed.createdAt == stored.createdAt &&
        signed.membershipVersion == stored.membershipVersion + 1 &&
        !signed.isDissolved &&
        signed.hasActiveMember(me.deviceId)) {
      final parent = await history.membershipPublication(
        groupId,
        proofId: head.parents.single,
      );
      if (!current() || !publication.current()) return;
      final before = parent?.head.group;
      recover =
          parent != null &&
          parent.current() &&
          before != null &&
          before.createdAt == stored.createdAt &&
          before.membershipVersion == stored.membershipVersion &&
          GroupMembershipHistory.sameMembership(before, stored.signedView);
    }
    // Keep what this device knows beyond the record (routes, addresses) for
    // members whose keys the record pins.
    final profiles = [
      for (final profile in signed.memberProfiles)
        if (stored.memberProfileFor(profile.deviceId) case final known?
            when _sameGroupProfileIdentity(profile, known))
          known
        else
          profile,
    ];
    final merged = GroupRecord.fromJson({
      ...signed
          .copyWith(
            memberProfiles: profiles,
            profileRevision: max(
              signed.profileRevision,
              stored.profileRevision,
            ),
          )
          .toJson(),
      'localRemovedAt': stored.localRemovedAt?.toIso8601String(),
    });
    for (final entry in merged.memberAccounts) {
      final list = _pinnedLists.get(entry.listDigest);
      if (list != null) {
        _pinnedLists.markVerified(entry.listDigest, entry.accountKeyBase64);
      }
    }
    _upsertGroup(merged);
    _ensureGroupConversation(_groupById(groupId)!);
    _persistPinnedLists();
    final status = 'Updated group ${merged.title}.';
    if (recover) {
      final next = _groupById(groupId)!;
      await _reserveSignedMembership(
        next,
        proofId: head.id,
        targetDeviceIds: {...next.activeMemberDeviceIds, ...removed},
        reason: 'devices',
        status: status,
      );
    } else {
      await _persist(status);
    }
    if (identical(session, _contactApprovalOwner)) _scheduleOwnerWriter(groupId);
  }

  String _announcementKey(
    GroupRecord group,
    IdentityRecord me,
    AccountDeviceList list,
  ) =>
      '${list.version}|${group.membershipVersion}|'
      '${group.memberDeviceIds.contains(me.deviceId)}';

  /// Offers the current list once per version and membership change.
  void _announceOnGroupChange(GroupRecord group) {
    final me = _snapshot.identity;
    final list = accountDevices;
    if (me == null || list == null) return;
    final mine = group.memberAccounts.any((e) => e.accountId == me.accountId);
    if (!mine) return;
    final key = _announcementKey(group, me, list);
    if (_announcedFor[group.groupId] == key) return;
    _announcedFor[group.groupId] = key;
    _announceOwnDeviceList(onlyGroup: group.groupId);
  }

  /// A link is not a group admission. Once this account is in the signed
  /// membership, its devices obtain content through authenticated group
  /// history. Device-only memberships keep their legacy mirror path.
  bool _hasGroupAccount(GroupRecord group) {
    final me = identity;
    return me != null &&
        group.memberAccounts.any((entry) => entry.accountId == me.accountId);
  }

  bool _allowGroupGrant(GroupRecord group, String target) {
    if (group.localRemovedAt != null ||
        group.isDissolved ||
        group.removedDeviceIds.contains(target)) {
      return false;
    }
    if (!_hasGroupAccount(group)) return true;
    final profile = group.memberProfileFor(target);
    final cert = accountDevices?.deviceFor(target);
    return profile != null &&
        cert != null &&
        group.hasActiveMember(target) &&
        profile.accountId == identity?.accountId &&
        cert.accountId == profile.accountId &&
        cert.encryptionKeyBase64 == profile.publicKeyBase64 &&
        cert.signingKeyBase64 == profile.signingPublicKeyBase64 &&
        (cert.irohEndpointId ?? signingKeyHex(cert.signingKeyBase64)) ==
            profile.irohEndpointId;
  }

  /// The authenticated link grant contains our verified account list.
  /// Resolve an automatic sibling against that list in isolation, before
  /// the group has a local journal or any of its historical lists.
  /// Confirmation requires the exact approval pin, just as on a live join.
  bool _allowAccountLinkGrant(GroupRecord incoming) {
    final me = identity;
    final own = accountDevices;
    if (me == null ||
        own == null ||
        own.accountId != me.accountId ||
        own.revoked.containsKey(me.deviceId)) {
      return false;
    }
    final entry = incoming.memberAccounts
        .where((e) => e.accountId == me.accountId)
        .firstOrNull;
    final cert = own.deviceFor(me.deviceId);
    if (entry == null ||
        entry.accountKeyBase64 != me.accountKeyPublicBase64 ||
        entry.listVersion > own.version ||
        (entry.listVersion == own.version &&
            deviceListDigest(own) != entry.listDigest) ||
        entry.excludedDeviceIds.contains(me.deviceId) ||
        cert == null ||
        _deviceIdentityConflicts(me.deviceId, cert)) {
      return false;
    }
    if (incoming.confirmNewDevices &&
        (!entry.approvedDeviceIds.contains(me.deviceId) ||
            !_pinnedLists.isVerified(entry.listDigest, entry.accountKeyBase64) ||
            !matchesGroupDevicePin(
              cert,
              _pinnedLists.pinnedListFor(entry)?.deviceFor(me.deviceId),
            ))) {
      return false;
    }
    final isolated = DeviceListView(groupId: incoming.groupId)
      ..offerVerified(own, accountKey: entry.accountKeyBase64);
    final resolved = resolveGroup(
      incoming.signedView,
      isolated,
      pinnedLists: _pinnedLists,
    );
    return _allowGroupGrant(resolved.group, me.deviceId);
  }

  bool _allowGroupMirror(GroupRecord group, String target) =>
      group.localRemovedAt == null &&
      !_hasGroupAccount(group) &&
      !group.hasActiveMember(target) &&
      !group.removedDeviceIds.contains(target);

  /// A raw account page has no admission checkpoints or author proof.
  /// Never let that page replace a signed group pull. This also applies
  /// to an older request or a queued page after a membership change.
  bool _allowDelegatedHistory(String chat, {String? peer}) {
    if (!chat.startsWith('group:')) return true;
    final group = _historyGroup(chat.substring(6));
    if (group == null ||
        group.localRemovedAt != null ||
        _hasGroupAccount(group) ||
        !isActiveInGroup(group)) {
      return false;
    }
    if (peer == null) return true;
    if (group.removedDeviceIds.contains(peer)) return false;
    if (group.hasActiveMember(identity!.deviceId)) {
      return !group.hasActiveMember(peer);
    }
    return group.mirroredVia == peer;
  }

  // ---- Passing events on between the devices of an account ---------------

  static const int _maxPokeIds = 16;
  static const int _maxPassOnQueues = 64;
  static const int _maxHaveIds = 256;
  static const Duration _haveDelay = Duration(milliseconds: 300);

  void setGatewayGraceForTesting(Duration grace, {bool allSlow = false}) {
    _gatewayGrace = grace;
    _assumeSlowRoutes = allSlow;
  }

  void setPassOnStepForTesting(Duration step) => _passOnStep = step;

  @visibleForTesting
  bool needsGroupCatchUpForTesting(String groupId, String peer) =>
      _catchUpNeeded.contains(jsonEncode([groupId, peer]));

  /// The other effective devices of this device's own member account.
  List<String> _siblingsInGroup(GroupRecord group) {
    final me = _snapshot.identity;
    if (me == null ||
        group.localRemovedAt != null ||
        !group.hasActiveMember(me.deviceId) ||
        !group.memberAccounts.any(
          (e) =>
              e.accountId == me.accountId &&
              e.accountKeyBase64 == me.accountKeyPublicBase64,
        )) {
      return const [];
    }
    return [
      for (final id in group.activeMemberDeviceIds)
        if (id != me.deviceId &&
            group.memberProfileFor(id)?.accountId == me.accountId)
          id,
    ];
  }

  /// An event became durable in a group's journal. The account's other
  /// devices are told it is there (a small poke with the event ids, no
  /// content): they pull it through the authenticated history sync if they
  /// lack it. Pokes wait their turn by rank, so the best placed device pokes
  /// first, and a sibling that says it has the events (`have`) is not poked.
  void _noteEventImported(String groupId, GroupHistoryEvent event) {
    final me = _snapshot.identity;
    final group = _groupById(groupId);
    if (_disposed ||
        me == null ||
        group == null ||
        event.kind == GroupEventKind.membership) {
      return;
    }
    final siblings = _siblingsInGroup(group);
    if (siblings.isEmpty) return;
    final own = event.authorAccountId == me.accountId;
    final delay = own
        ? _haveDelay
        : _rankedPassOnDelay(groupId, siblings, event);
    for (final sibling in siblings) {
      if (event.authorDeviceId == sibling) continue;
      final key = jsonEncode([groupId, sibling]);
      final queue = _passOnQueue[key];
      if (queue == null &&
          _passOnTimers.length >= _maxPassOnQueues &&
          !_passOnTimers.containsKey(key)) {
        _markGroupCatchUp(key);
        continue;
      }
      final ids = queue ?? (_passOnQueue[key] = <String>{});
      if (ids.length >= _maxPokeIds) {
        // More than a poke carries: the sibling is asked to catch up.
        _markGroupCatchUp(key);
      } else {
        ids.add(event.eventId);
      }
      // A stream of imports must not keep restarting the first wait.
      _armGroupPassOn(key, delay + _haveDelay);
    }
    // Tell the siblings this device has what it was told of, so they do not
    // poke it.
    if (!own) _queueHave(groupId, siblings, event.eventId);
  }

  /// Rank devices by who heard the author lately. Hearing a sibling
  /// ourselves says nothing about that sibling hearing the author.
  Duration _rankedPassOnDelay(
    String groupId,
    List<String> siblings,
    GroupHistoryEvent event,
  ) {
    final me = _requireIdentity();
    final now = _now().toUtc();
    final scores = <String, RouteScore>{
      me.deviceId: _routeScoreFor(event.authorDeviceId, now),
    };
    for (final sibling in siblings) {
      final report = _syncContactsAllowed ? _ownReach[sibling] : null;
      final heard = report?.$2[event.authorDeviceId];
      final elapsed = report == null ? null : now.difference(report.$1);
      scores[sibling] = RouteScore(
        heardAgo: heard == null || elapsed == null || elapsed.isNegative
            ? null
            : elapsed + Duration(seconds: heard),
      );
    }
    final ranked = rankGateways('$groupId|${event.authorDeviceId}', scores);
    final delay = passOnDelay(me.deviceId, ranked, step: _passOnStep);
    return _passOnStep == Duration.zero ? delay : delay + _receivedSyncDelay;
  }

  void _markGroupCatchUp(String key) {
    if (_catchUpNeeded.contains(key)) return;
    if (_catchUpNeeded.length >= _maxPassOnQueues) {
      _catchUpNeeded.remove(_catchUpNeeded.first);
    }
    _catchUpNeeded.add(key);
  }

  bool get _groupPassOnOnline =>
      !_disposed &&
      conestActive &&
      _networkCostClass != NetworkCostClass.offline;

  void _armGroupPassOn(String key, Duration delay) {
    if (_passOnTimers.containsKey(key)) return;
    if (!_groupPassOnOnline || _passOnTimers.length >= _maxPassOnQueues) {
      _passOnQueue.remove(key);
      _markGroupCatchUp(key);
      return;
    }
    late final Timer timer;
    timer = Timer(delay, () {
      if (!identical(_passOnTimers[key], timer)) return;
      _passOnTimers.remove(key);
      unawaited(_flushPassOn(key));
    });
    _passOnTimers[key] = timer;
  }

  /// A fresh connection can restore a sibling-only path even when sharing
  /// contact reach reports is disabled. Schedule at most one retry per pair.
  void _resumeGroupPassOn([String? peer]) {
    if (!_groupPassOnOnline || _catchUpNeeded.isEmpty) return;
    for (final key in _catchUpNeeded) {
      if (_passOnTimers.length >= _maxPassOnQueues) break;
      if (peer == null || (jsonDecode(key) as List).last == peer) {
        _armGroupPassOn(key, Duration.zero);
      }
    }
  }

  bool _isCurrentSibling(String groupId, String peer) {
    if (_disposed) return false;
    final group = _groupById(groupId);
    if (group == null || !_siblingsInGroup(group).contains(peer)) return false;
    final revoked = accountDevices?.revoked;
    return revoked == null ||
        (!revoked.containsKey(peer) &&
            !revoked.containsKey(identity?.deviceId));
  }

  RouteScore _routeScoreFor(String deviceId, DateTime now) {
    final record = _reachability.recordByDeviceId(deviceId);
    return RouteScore.local(
      now,
      record?.lastAnySignalAt,
      record?.lastTwoWaySuccessAt,
    );
  }

  void _queueHave(String groupId, List<String> siblings, String eventId) {
    for (final sibling in siblings) {
      final key = jsonEncode([groupId, sibling]);
      if (_haveQueue.length >= _maxPassOnQueues &&
          !_haveQueue.containsKey(key)) {
        continue;
      }
      final pending = _haveQueue.putIfAbsent(key, () => <String>{});
      if (pending.length < _maxPokeIds) pending.add(eventId);
      _haveTimers[key] ??= Timer(_haveDelay, () => _flushHave(key));
    }
  }

  Future<void> _flushHave(String key) async {
    _haveTimers.remove(key);
    final ids = _haveQueue.remove(key);
    if (!_groupPassOnOnline || ids == null || ids.isEmpty) return;
    final parts = (jsonDecode(key) as List).cast<String>();
    if (!_isCurrentSibling(parts.first, parts.last)) return;
    try {
      await _groupHistory.send(parts.first, parts.last, {
        'version': 1,
        'groupId': parts.first,
        'type': 'have',
        'ids': ids.toList(),
      });
    } catch (_) {
      // Only a hint: the sibling pokes anyway, and the poke is harmless.
    }
  }

  Future<void> _flushPassOn(String key) async {
    final ids = _passOnQueue.remove(key);
    final catchUp = _catchUpNeeded.remove(key);
    if (_disposed) return;
    final parts = (jsonDecode(key) as List).cast<String>();
    final groupId = parts.first;
    final sibling = parts.last;
    final theyHave = _haveFrom.remove(key) ?? const <String>{};
    if (!_isCurrentSibling(groupId, sibling)) return;
    final session = _contactApprovalOwner;
    final wanted = [
      for (final id in ids ?? const <String>{})
        if (!theyHave.contains(id)) id,
    ];
    if (wanted.isEmpty && !catchUp) return;
    if (!_groupPassOnOnline) {
      _markGroupCatchUp(key);
      return;
    }
    final history = _groupHistoryService;
    final revision = history?.connectionRevision;
    try {
      await _groupHistory.send(groupId, sibling, {
        'version': 1,
        'groupId': groupId,
        'type': catchUp ? 'catchup' : 'poke',
        if (!catchUp) 'ids': wanted,
      });
    } catch (_) {
      if (identical(session, _contactApprovalOwner) &&
          identical(history, _groupHistoryService) &&
          _isCurrentSibling(groupId, sibling)) {
        _markGroupCatchUp(key);
        // Connectivity may have changed before this failure returned.
        // Retry on that new connection only, never on a stationary link.
        if (history != null &&
            !identical(revision, history.connectionRevision)) {
          _armGroupPassOn(key, Duration.zero);
        }
      }
    }
  }

  /// A `poke`, `have` or `catchup` from a device of this account.
  Future<void> _handlePassOnMessage(
    GroupRecord group,
    ContactRecord sender,
    Map<String, dynamic> message,
  ) async {
    if (sender.accountId != identity?.accountId ||
        !_isCurrentSibling(group.groupId, sender.deviceId)) {
      return;
    }
    final type = message['type'];
    final raw = message['ids'];
    final ids = <String>[
      if (raw is List)
        for (final id in raw.take(_maxPokeIds))
          if (id is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) id,
    ];
    final key = jsonEncode([group.groupId, sender.deviceId]);
    switch (type) {
      case 'have':
        if (_haveFrom.length >= _maxPassOnQueues &&
            !_haveFrom.containsKey(key)) {
          return;
        }
        final held = _haveFrom.putIfAbsent(key, () => <String>{});
        for (final id in ids) {
          if (held.length < _maxHaveIds) held.add(id);
        }
      case 'poke':
        if (ids.isEmpty) return;
        final session = _contactApprovalOwner;
        final retained = await _groupHistory.retainedIdsOf(group.groupId, ids);
        if (!identical(session, _contactApprovalOwner) ||
            !_isCurrentSibling(group.groupId, sender.deviceId)) {
          return;
        }
        for (final id in retained) {
          _queueHave(group.groupId, [sender.deviceId], id);
        }
        if (ids.every(retained.contains)) return;
        _scheduleGroupHistorySync(
          group.groupId,
          sender.deviceId,
          passOn: false,
        );
      case 'catchup':
        _scheduleGroupHistorySync(
          group.groupId,
          sender.deviceId,
          passOn: false,
        );
    }
  }

  // ---- The gateway of an account (slow routes) ---------------------------

  /// An ACK belongs to a specific pair of active devices. Re-read the
  /// resolved group at the caller after any wait, including decryption.
  bool _groupReceiptCurrent(GroupRecord group, ContactRecord contact) {
    final me = identity;
    if (me == null ||
        _disposed ||
        !conestActive ||
        group.isDissolved ||
        group.localRemovedAt != null ||
        !group.hasActiveMember(me.deviceId) ||
        !group.hasActiveMember(contact.deviceId)) {
      return false;
    }
    final current = _groupMemberContact(group, contact.deviceId);
    if (current == null ||
        current.pendingVerification ||
        current.replacedByDeviceId != null ||
        current.accountId != contact.accountId ||
        !MessengerController._sameKeys(current, contact)) {
      return false;
    }
    // A direct contact's replacement keys cannot stand in for the
    // device covered by the signed membership, even under the same id.
    final profile = group.memberProfileFor(contact.deviceId);
    if (profile == null) return group.memberAccounts.isEmpty;
    return profile.publicKeyBase64 == contact.publicKeyBase64 &&
        (profile.signingPublicKeyBase64 == null ||
            profile.signingPublicKeyBase64 == contact.signingPublicKeyBase64) &&
        (group.accountOf(contact.deviceId) == null ||
            profile.accountId == contact.accountId);
  }

  /// A live envelope may claim a journal position before the signed row
  /// is present. Until then every device still needs its own live copy.
  bool _accountReadSignedGroupText(
    GroupRecord group,
    String deviceId,
    ChatMessage message,
  ) =>
      message.verifiedGroupHistoryEventId != null &&
      message.groupFile == null &&
      accountHasRead(group, deviceId, message.recipientStates);

  /// Whether a group message to [contact] waits for another device of the
  /// same member account: on routes that are not free, one device per account
  /// (the gateway, elected by reach) gets the message and passes it on; a
  /// device that can be reached directly now, or one whose turn comes
  /// because the grace is over, gets it from the sender.
  bool _deferForGateway(
    GroupRecord group,
    ContactRecord contact,
    ChatMessage message,
  ) {
    if (_accountReadSignedGroupText(group, contact.deviceId, message)) {
      return true;
    }
    // A live-only message cannot be recovered through a journal poke.
    if (message.verifiedGroupHistoryEventId == null) return false;
    final entry = group.accountOf(contact.deviceId);
    if (entry == null) return false;
    final now = _now().toUtc();
    final age = now.difference(message.createdAt.toUtc());
    if (age.isNegative || age >= _gatewayGrace) return false;
    final score = _routeScoreFor(contact.deviceId, now);
    if (score.direct && !_assumeSlowRoutes) return false;
    final devices = groupAccountGateways(
      group,
      entry.accountId,
      message.recipientStates,
    );
    if (devices.isEmpty) return false;
    if (devices.length == 1) return devices.single != contact.deviceId;
    final gateway = electGateway('${group.groupId}|${entry.accountId}', {
      for (final id in devices) id: _routeScoreFor(id, now),
    });
    return gateway != null && gateway != contact.deviceId;
  }

  // ---- A sibling stands in when the owner's app is away -----------------

  void setDeputyDelayForTesting(Duration delay) => _deputyDelay = delay;

  /// A device of a member account, in a group where every member knows
  /// accounts, writes two records when the owner's app has not (after a
  /// delay): the revocation pin for its own account (so a stolen sibling
  /// loses its seat), and the handoff of ownership when the owner's device
  /// was revoked by its own account and this is the smallest remaining admin
  /// device. Both are checked by the signed history like any record.
  void _scheduleDeputy(String groupId) {
    final me = _snapshot.identity;
    final group = _groupById(groupId);
    if (_disposed ||
        me == null ||
        group == null ||
        group.localRemovedAt != null ||
        group.isDissolved ||
        group.ownerDeviceId == me.deviceId ||
        !group.memberDeviceIds.contains(me.deviceId) ||
        !group.memberAccounts.any((e) => e.accountId == me.accountId)) {
      return;
    }
    final revoked = _deviceListViews[groupId]?.revoked(me.accountId);
    if (revoked == null ||
        !group.memberProfiles.any(
          (profile) =>
              profile.accountId == me.accountId &&
              revoked.contains(profile.deviceId),
        )) {
      return;
    }
    if (_groupDeputyTimers.containsKey(groupId)) return;
    _groupDeputyTimers[groupId] = Timer(_deputyDelay, () {
      _groupDeputyTimers.remove(groupId);
      if (_disposed) return;
      unawaited(
        _runDeputy(groupId).catchError((Object error) {
          appendDebugLog('Deputy record not written: $error');
        }),
      );
    });
  }

  // A local display edit replaces the identity object. A fresh operation
  // can still run for that same installation and signed account list.
  bool _sameGroupWriterSession(
    IdentityRecord me,
    Object generation,
    Object session,
    GroupHistoryCoordinator history,
  ) {
    if (!identical(session, _contactApprovalOwner) ||
        !identical(history, _groupHistoryService)) {
      return false;
    }
    final live = _accountOperationOwner(me, generation);
    return live != null &&
        identical(me.accountDeviceList, live.accountDeviceList);
  }

  bool _samePublishedMembership(GroupRecord group) {
    final fresh = _groupById(group.groupId);
    return fresh != null &&
        fresh.localRemovedAt == null &&
        !fresh.isDissolved &&
        fresh.createdAt == group.createdAt &&
        fresh.membershipVersion == group.membershipVersion &&
        GroupMembershipHistory.sameMembership(
          group.signedView,
          fresh.signedView,
        );
  }

  Future<void> _runDeputy(String groupId) async {
    final me = _snapshot.identity;
    final session = _contactApprovalOwner;
    final generation = _contactApprovalGeneration;
    final group = _groupById(groupId);
    if (_disposed ||
        session == null ||
        me == null ||
        group == null ||
        group.localRemovedAt != null ||
        group.isDissolved ||
        group.ownerDeviceId == me.deviceId ||
        !group.hasActiveMember(me.deviceId)) {
      return;
    }
    final history = _groupHistory;
    final view = _viewOf(groupId);
    final epoch = view.epoch;
    bool sameClaim() =>
        !_disposed &&
        identical(session, _contactApprovalOwner) &&
        identical(me, identity) &&
        identical(history, _groupHistoryService) &&
        identical(view, _deviceListViews[groupId]) &&
        view.epoch == epoch;
    // A profile edit replaces the local identity or displayed group even
    // when the account and its signed list are unchanged. Retire this
    // attempt and schedule a new election, never reuse the old decision.
    void retryAfterPublication() {
      if (!_sameGroupWriterSession(me, generation, session, history) ||
          !identical(view, _deviceListViews[groupId]) ||
          view.epoch != epoch ||
          !_samePublishedMembership(group)) {
        return;
      }
      _scheduleDeputy(groupId);
    }

    final claim = await history.deputyClaim(groupId);
    if (claim == null) return;
    if (!sameClaim() || !identical(group, _groupById(groupId))) {
      retryAfterPublication();
      return;
    }
    // A profile announcement can change locally displayed capabilities.
    // Elect from the signed projection, exactly as the validator will.
    final head = claim.authority;
    final signed = head.group;
    if (!claim.resolving && signed.membershipVersion > group.membershipVersion) {
      // The prior attempt may already have reached the journal when a
      // profile refresh interrupted publication to the local group list.
      await _adoptMembershipHead(groupId);
      return;
    }
    final entry = signed.memberAccounts
        .where((e) => e.accountId == me.accountId)
        .firstOrNull;
    final current = view.current(me.accountId);
    if (entry == null ||
        current == null ||
        (!claim.resolving &&
            signed.membershipVersion != group.membershipVersion) ||
        entry.accountKeyBase64 != me.accountKeyPublicBase64 ||
        current.version <= entry.listVersion ||
        !view.canPinCurrent(entry, _pinnedLists) ||
        // Older validators require a deputy to preserve all approvals.
        // When an approved device left its list only the owner can re-pin.
        entry.approvedDeviceIds.any((id) => current.deviceFor(id) == null)) {
      return;
    }
    final deputy = GroupAuthorityCore.deputy(
      signed,
      entry,
      view.revoked(me.accountId),
    );
    if (deputy == null ||
        deputy.signer != me.deviceId ||
        (claim.resolving && !deputy.handoff)) {
      return;
    }
    // GroupRecord always includes its owner in memberDeviceIds. Transfer
    // ownership first so removing the old owner cannot put it straight back.
    final base = deputy.handoff
        ? signed.copyWith(ownerDeviceId: me.deviceId)
        : signed;
    final digest = _pinnedLists.put(current);
    final next = _withoutDevices(base, deputy.removed).copyWith(
      memberAccounts: [
        for (final held in signed.memberAccounts)
          held.accountId == entry.accountId
              ? held.copyWith(listVersion: current.version, listDigest: digest)
              : held,
      ],
      membershipVersion: claim.nextVersion,
      updatedAt: _now().toUtc(),
    );
    void validateDecision(String id) {
      if (!identical(me, identity) || !identical(group, _groupById(groupId))) {
        throw _GroupPublicationChanged();
      }
      if (id != head.id ||
          !sameClaim() ||
          !identical(current, view.current(me.accountId))) {
        throw StateError('The group changed meanwhile; try again.');
      }
    }

    _persistPinnedLists();
    final GroupRecord stored;
    try {
      stored = await _commitGroupChange(
        next,
        validateDecision: validateDecision,
        deputy: claim,
      );
    } on _GroupPublicationChanged {
      retryAfterPublication();
      rethrow;
    }
    _persistPinnedLists();
    await _persist('Updated the devices of ${next.title}.');
    if (!sameClaim() || !identical(_groupById(groupId), stored)) return;
    await _sendGroupMembershipUpdate(
      stored,
      targetDeviceIds: {
        ...next.activeMemberDeviceIds,
        ...signed.activeMemberDeviceIds,
      }.where((id) => id != me.deviceId).toList(),
      reason: deputy.handoff ? 'transfer_ownership' : 'devices',
    );
  }

  // ---- Announcing this account's list ---------------------------------

  /// Tells the groups this account is a member of its current device list
  /// (after a change, and when a new group is joined). One run at a time per
  /// group; sends go through the queue, never on an inbound path.
  void _announceOwnDeviceList({String? onlyGroup}) {
    final me = _snapshot.identity;
    if (_disposed || me == null || me.accountKeyPublicBase64 == null) return;
    for (final group in _snapshot.groups) {
      if (onlyGroup != null && group.groupId != onlyGroup) continue;
      if (group.localRemovedAt != null || group.isDissolved) continue;
      final mine = group.memberAccounts.any(
        (entry) => entry.accountId == me.accountId,
      );
      final deviceOnly = !mine && group.hasActiveMember(me.deviceId);
      // A device-only member that became an account offers its upgrade.
      if (!mine && !(deviceOnly && me.accountUpgrade != null)) continue;
      // This account's list changed: the group follows it at once here.
      if (mine) _upsertGroup(group);
      _scheduleDeputy(group.groupId);
      unawaited(_queueAnnouncement(group.groupId));
    }
  }

  @visibleForTesting
  bool announcingDeviceListForTesting(String groupId) =>
      _announcing.containsKey(groupId);

  @visibleForTesting
  Future<void> announceDeviceListForTesting(
    String groupId,
    Future<void> Function(String, Map<String, Object?>) send,
  ) => _queueAnnouncement(groupId, send: send);

  @visibleForTesting
  Set<String> waitingForDeviceListForTesting(String groupId) {
    final backlog = _groupAnnouncementBacklog;
    return {
      ...?backlog.waiting[groupId]?.recipients.keys,
      ...?backlog.ready[groupId]?.recipients.keys,
    };
  }

  /// Promote parked recipients exactly once on a new connection. Keep
  /// failures of this pass out of the ready queue until the next change.
  void _resumeGroupAnnouncements() {
    final backlog = _groupAnnouncementBacklog;
    backlog.ready.addAll(backlog.waiting);
    backlog.waiting.clear();
    _drainGroupAnnouncements();
  }

  void _drainGroupAnnouncements() {
    final backlog = _groupAnnouncementBacklog;
    final generation = backlog.generation;
    while (_groupPassOnOnline &&
        backlog.running < 2 &&
        backlog.ready.isNotEmpty) {
      final id = backlog.ready.keys.first;
      final retry = backlog.ready.remove(id)!;
      backlog.running++;
      unawaited(
        _queueAnnouncement(id, retry: retry).whenComplete(() {
          if (!identical(generation, backlog.generation)) return;
          backlog.running--;
          _drainGroupAnnouncements();
        }),
      );
    }
  }

  Future<void> _queueAnnouncement(
    String groupId, {
    Future<void> Function(String, Map<String, Object?>)? send,
    _DeferredAnnouncement? retry,
  }) async {
    final session = _contactApprovalOwner;
    final me = identity;
    final group = _groupById(groupId);
    if (_disposed || session == null || me == null || group == null) return;
    if (retry != null &&
        (!identical(session, retry.session) ||
            me.deviceId != retry.device ||
            me.accountId != retry.account)) {
      return;
    }
    final backlog = _groupAnnouncementBacklog;
    backlog.waiting.remove(groupId);
    backlog.ready.remove(groupId);
    final active = _announcing[groupId];
    if (active != null && identical(session, active.session)) {
      active.offer(me, group);
      return;
    }
    final work = _announcing[groupId] = _GroupAnnouncement(session)
      ..offer(me, group);
    bool current() =>
        !_disposed &&
        identical(session, _contactApprovalOwner) &&
        identity?.deviceId == me.deviceId &&
        identity?.accountId == me.accountId &&
        identical(work, _announcing[groupId]);
    try {
      var targets = retry?.recipients;
      while (current() && work.pending) {
        work.pending = false;
        if (_loadingGroupHistory != null || _closingGroupHistory != null) {
          return;
        }
        final history = _groupHistory;
        final connection = history.connectionRevision;
        final missed = <String, _AnnouncementTarget>{};
        await _announceDeviceListNow(
          groupId,
          () => current() && !work.pending,
          send,
          connection: connection,
          targets: targets,
          missed: missed,
        );
        targets = null;
        if (!current() ||
            work.pending ||
            missed.isEmpty ||
            !identical(history, _groupHistoryService)) {
          continue;
        }
        // Reconnect may have happened while a transport was failing.
        if (_groupPassOnOnline &&
            !identical(connection, history.connectionRevision)) {
          targets = missed;
          work.pending = true;
        } else {
          backlog.waiting[groupId] = (
            session: session,
            device: me.deviceId,
            account: me.accountId,
            recipients: missed,
          );
        }
      }
    } finally {
      if (identical(work, _announcing[groupId])) _announcing.remove(groupId);
    }
  }

  Future<void> _announceDeviceListNow(
    String groupId,
    bool Function() active,
    Future<void> Function(String, Map<String, Object?>)? send, {
    required Object connection,
    required Map<String, _AnnouncementTarget>? targets,
    required Map<String, _AnnouncementTarget> missed,
  }) async {
    try {
      final group = _groupById(groupId);
      final me = _snapshot.identity;
      final list = accountDevices;
      if (group == null ||
          me == null ||
          list == null ||
          group.localRemovedAt != null ||
          group.isDissolved ||
          !group.hasActiveMember(me.deviceId) ||
          list.revoked.containsKey(me.deviceId)) {
        return;
      }
      final mine = group.memberAccounts.any(
        (e) =>
            e.accountId == me.accountId &&
            e.accountKeyBase64 == me.accountKeyPublicBase64,
      );
      if (!mine && me.accountUpgrade == null) return;
      final history = _groupHistory;
      final generation = _contactApprovalGeneration;
      bool current() {
        if (!active() || !identical(history, _groupHistoryService)) {
          return false;
        }
        final live = _accountOperationOwner(me, generation);
        final now = _groupById(groupId);
        return live != null &&
            identical(live.accountDeviceList, me.accountDeviceList) &&
            now != null &&
            now.membershipVersion == group.membershipVersion &&
            now.localRemovedAt == null &&
            !now.isDissolved &&
            now.hasActiveMember(me.deviceId);
      }

      final payload = !_groupPassOnOnline
          ? null
          : <String, Object?>{
              'version': 1,
              'groupId': groupId,
              'type': 'devices',
              'lists': [list.toJson()],
              'announce': _groupProfileForIdentity(me).toJson(),
              // The account's other devices, with the routes this device knows for
              // them, so a new device is reachable as soon as it is listed.
              'siblings': [
                for (final device in ownDevices.take(8))
                  _groupProfileForContact(device).toJson(),
              ],
              if (!mine && me.accountUpgrade != null)
                'upgrade': me.accountUpgrade,
              if (mine) 'cutoffs': await _cutoffsFor(group, me, list, current),
            };
      for (final device in group.activeMemberDeviceIds.take(64)) {
        if (!current()) return;
        final live = _groupById(groupId)!;
        if (device == me.deviceId ||
            list.revoked.containsKey(device) ||
            !live.hasActiveMember(device)) {
          continue;
        }
        final profile = live.memberProfileFor(device);
        final target = targets?[device];
        if (profile == null ||
            (targets != null && target?.account != profile.accountId) ||
            !profile.featureCapabilities.contains(
              ApplicationCapability.groupAccountsV1,
            )) {
          continue;
        }
        if (payload == null ||
            !_groupPassOnOnline ||
            !identical(connection, history.connectionRevision)) {
          missed[device] = target ?? (account: profile.accountId, retry: false);
          continue;
        }
        try {
          if (send == null) {
            await history.send(groupId, device, payload);
          } else {
            await send(device, payload);
          }
        } catch (error) {
          // One reconnect retry after an attempted send. An explicit
          // refusal, cancellation or exhausted allowance is final.
          if (target?.retry != true &&
              error is! NoAllowedRouteException &&
              error is! TransportSendCancelled &&
              error is! LimiterRefused) {
            missed[device] = (account: profile.accountId, retry: true);
          }
          appendDebugLog('Device list not sent to $device: $error');
        }
      }
    } catch (error) {
      appendDebugLog('Device list announcement failed: $error');
    }
  }

  /// Where each device this account revoked ends, as far as this device's
  /// copy of the group's history shows it: signed with this device's key, for
  /// devices no signed record ever listed. At most [_maxCutoffsPerMessage].
  Future<List<Map<String, Object?>>> _cutoffsFor(
    GroupRecord group,
    IdentityRecord me,
    AccountDeviceList list,
    bool Function() current,
  ) async {
    final privateKey = me.signingPrivateKeyBase64;
    final publicKey = me.signingPublicKeyBase64;
    if (privateKey == null ||
        publicKey == null ||
        list.revoked.containsKey(me.deviceId)) {
      return const [];
    }
    final result = <Map<String, Object?>>[];
    for (final revoked in list.revoked.keys.take(_maxCutoffsPerMessage)) {
      if (!current()) return const [];
      if (group.memberDeviceIds.contains(revoked)) continue;
      final head = await _groupHistory.authorHeadOf(group.groupId, revoked);
      if (!current()) return const [];
      if (head == null || head.authorAccountId != me.accountId) continue;
      final cutoff = await AccountCutoff.sign(
        groupId: group.groupId,
        accountId: me.accountId,
        deviceId: revoked,
        sequence: head.sequence,
        eventId: head.eventId,
        signerDeviceId: me.deviceId,
        signerPublicKeyBase64: publicKey,
        signerPrivateKeyBase64: privateKey,
      );
      result.add(cutoff.toJson());
    }
    return result;
  }

  // ---- The owner's automatic records ----------------------------------

  /// One writer keeps the signed record in step with the accounts' lists:
  /// the owner's app. Debounced per group; cancelled on dispose.
  void _scheduleOwnerWriter(String groupId, {Duration? after}) {
    final me = _snapshot.identity;
    final group = _groupById(groupId);
    if (_disposed || me == null || group == null) return;
    if (after == null) _publishMembershipConflict(groupId);
    if (group.ownerDeviceId != me.deviceId) {
      // A late head can change a blocked election without changing our
      // account list. Reconsider it on membership and list events only.
      if (after == null) _scheduleDeputy(groupId);
      return;
    }
    if (group.memberAccounts.isEmpty && _pendingUpgrades[groupId] == null) {
      return;
    }
    _groupWriterTimers[groupId]?.cancel();
    _groupWriterTimers[groupId] = Timer(after ?? _ownerWriterDelay, () {
      _groupWriterTimers.remove(groupId);
      if (_disposed) return;
      unawaited(
        _runOwnerWriter(groupId).catchError((Object error) {
          appendDebugLog('Device record not written: $error');
        }),
      );
    });
  }

  /// Re-arms the writers after a start or a change of mode: the 24 hour
  /// wake for new devices of admin accounts comes from the stored times.
  void _rearmOwnerWriters({required bool online}) {
    _restoreGroupPulls();
    if (online) _resumePendingJoins();
    final parked = {
      for (final entry in _snapshot.parkedSiblingEnvelopes)
        entry.conversationId,
    };
    final session = _contactApprovalOwner;
    final me = identity;
    final own = accountDevices;
    for (final group in _snapshot.groups) {
      _scheduleOwnerWriter(group.groupId);
      if (parked.contains(group.groupId)) _replaySiblingParked(group.groupId);
      if (session != null &&
          me != null &&
          own != null &&
          own.revoked.isNotEmpty) {
        _recoverGroupRevocation(group, session, me, own);
      }
    }
    if (online && _groupPassOnOnline) _resumeGroupAnnouncements();
  }

  /// A restart loses the in-memory send queue. A verified group pin that
  /// still lists a revoked device is durable evidence of work left to do.
  /// Only queue a notice for that gap, never reannounce every group at boot.
  void _recoverGroupRevocation(
    GroupRecord group,
    Object session,
    IdentityRecord me,
    AccountDeviceList own,
  ) {
    final id = group.groupId;
    final backlog = _groupAnnouncementBacklog;
    final self = own.deviceFor(me.deviceId);
    if (_announcing.containsKey(id) ||
        backlog.waiting.containsKey(id) ||
        backlog.ready.containsKey(id) ||
        group.localRemovedAt != null ||
        !group.hasActiveMember(me.deviceId) ||
        own.accountId != me.accountId ||
        self == null ||
        _deviceIdentityConflicts(me.deviceId, self) ||
        own.revoked.containsKey(me.deviceId)) {
      return;
    }
    final entry = group.accountOf(me.deviceId);
    if (entry == null ||
        entry.accountId != me.accountId ||
        entry.accountKeyBase64 != me.accountKeyPublicBase64 ||
        entry.listVersion >= own.version ||
        _groupAccountKeyConflicts(entry) ||
        !_pinnedLists.isVerified(entry.listDigest, entry.accountKeyBase64)) {
      return;
    }
    final pin = _pinnedLists.pinnedListFor(entry);
    final view = _deviceListViews[id];
    final current = view?.current(me.accountId);
    if (pin == null ||
        !pin.devices.any((d) => own.revoked.containsKey(d.deviceId)) ||
        view == null ||
        current == null ||
        current.version != own.version ||
        !view.canPinCurrent(entry, _pinnedLists) ||
        deviceListDigest(current) != deviceListDigest(own)) {
      return;
    }
    final targets = <String, _AnnouncementTarget>{};
    for (final peer in group.activeMemberDeviceIds.take(64)) {
      if (peer == me.deviceId || own.revoked.containsKey(peer)) continue;
      final profile = group.memberProfileFor(peer);
      if (profile != null &&
          profile.featureCapabilities.contains(
            ApplicationCapability.groupAccountsV1,
          )) {
        targets[peer] = (account: profile.accountId, retry: false);
      }
    }
    if (targets.isEmpty) return;
    _announcedFor[id] = _announcementKey(group, me, own);
    backlog.waiting[id] = (
      session: session,
      device: me.deviceId,
      account: me.accountId,
      recipients: targets,
    );
  }

  bool _sameUpgrade(
    (AccountUpgrade, AccountDeviceList, DateTime)? current,
    (AccountUpgrade, AccountDeviceList, DateTime) expected,
  ) =>
      current != null &&
      identical(current.$1, expected.$1) &&
      identical(current.$2, expected.$2) &&
      identical(current.$3, expected.$3);

  // A later record omits the original fold proof, even if the local
  // projection retains it. Only a current signed proof permits removal.
  Future<void> _retireFoldedUpgrades(
    GroupRecord group,
    IdentityRecord owner,
    Future<void> Function()? beforePendingRead,
  ) async {
    final id = group.groupId;
    final pending = _pendingUpgrades[id];
    bool current() =>
        !_disposed &&
        identical(owner, identity) &&
        identical(group, _groupById(id)) &&
        identical(pending, _pendingUpgrades[id]);
    if (pending == null || !current()) return;
    final captured = Map.of(pending);
    final history = _groupHistory;
    if (beforePendingRead != null) await beforePendingRead();
    await history.visitCurrentMembership(id, (record) {
      if (!current() || !identical(history, _groupHistoryService)) return;
      final held = record.group;
      if (held.groupId != id ||
          held.ownerDeviceId != owner.deviceId ||
          held.membershipVersion != group.membershipVersion) {
        return;
      }
      final accounts = {for (final a in held.memberAccounts) a.accountId: a};
      final profiles = {for (final p in held.memberProfiles) p.deviceId: p};
      if (accounts.length != held.memberAccounts.length ||
          profiles.length != held.memberProfiles.length) {
        return;
      }
      final active = held.activeMemberDeviceIds.toSet()
        ..retainAll(group.activeMemberDeviceIds);
      for (final entry in captured.entries) {
        final device = entry.key;
        final now = pending[device];
        final upgrade = entry.value.$1;
        final account = accounts[upgrade.accountId];
        final profile = profiles[device];
        if (!_sameUpgrade(now, entry.value) ||
            !active.contains(device) ||
            upgrade.deviceId != device ||
            account == null ||
            profile == null ||
            account.accountKeyBase64 != upgrade.accountKeyBase64 ||
            profile.accountId != upgrade.accountId ||
            profile.signingPublicKeyBase64 != upgrade.deviceSigningKeyBase64 ||
            !mapEquals(account.upgrade, upgrade.toJson())) {
          continue;
        }
        pending.remove(device);
      }
    });
  }

  Future<void> _runOwnerWriter(
    String groupId, {
    Future<void> Function()? beforePendingRead,
  }) async {
    final me = _snapshot.identity;
    final session = _contactApprovalOwner;
    final group = _groupById(groupId);
    if (_disposed ||
        session == null ||
        me == null ||
        group == null ||
        group.ownerDeviceId != me.deviceId ||
        !group.hasActiveMember(me.deviceId) ||
        group.localRemovedAt != null ||
        group.isDissolved) {
      return;
    }
    final history = _groupHistory;
    final generation = _contactApprovalGeneration;
    try {
      await _writeOwnerRecord(
        group: group,
        me: me,
        session: session,
        history: history,
        beforePendingRead: beforePendingRead,
      );
    } finally {
      // Publication can interrupt the first journal read, an automatic
      // merge or the final pin write. Never resume the abandoned proposal.
      // A signed record already in the journal wins over another attempt.
      if ((!identical(me, identity) ||
              !identical(group, _groupById(groupId))) &&
          _sameGroupWriterSession(me, generation, session, history) &&
          _samePublishedMembership(group)) {
        await _adoptMembershipHead(groupId);
        if (_sameGroupWriterSession(me, generation, session, history) &&
            _samePublishedMembership(group)) {
          _scheduleOwnerWriter(groupId);
        }
      }
    }
  }

  Future<void> _writeOwnerRecord({
    required GroupRecord group,
    required IdentityRecord me,
    required Object session,
    required GroupHistoryCoordinator history,
    Future<void> Function()? beforePendingRead,
  }) async {
    final groupId = group.groupId;
    bool sameOwner() =>
        !_disposed &&
        identical(session, _contactApprovalOwner) &&
        identical(history, _groupHistoryService) &&
        identical(me, identity);
    bool sameGroup() => sameOwner() && identical(group, _groupById(groupId));

    // Behind (device lists lost in a crash): catch up first, sign later.
    final behind = await history.isBehind(groupId);
    if (!sameGroup()) return;
    if (behind) {
      final peer = group.activeMemberDeviceIds.firstWhere(
        (id) => id != me.deviceId,
        orElse: () => '',
      );
      if (peer.isNotEmpty) _scheduleGroupHistorySync(groupId, peer);
      return;
    }
    // A fork freezes the group: resolving it comes before anything else.
    // The first merge runs at once; later ones wait for the window like
    // every owner record.
    final conflict = await history.hasConflict(groupId);
    if (!sameGroup()) return;
    _publishMembershipConflict(groupId);
    if (history.loadedMembershipAhead(group)) {
      await _adoptMembershipHead(groupId);
      return;
    }
    if (conflict) {
      if (_mergeDue(groupId, note: false)) {
        await _mergeFork(groupId);
      } else {
        _scheduleOwnerWriter(groupId, after: _ownerRecordWindow);
      }
      return;
    }
    final signed = group.signedView;
    final view = _viewOf(groupId);
    final now = _now().toUtc();
    final capable = _groupAcceptsAccounts(signed);
    var next = signed;
    var changed = false;
    DateTime? wakeAt;
    // Folds first: a device-only member that became an account.
    final folds = <String, (AccountUpgrade, AccountDeviceList, DateTime)>{};
    GroupMembershipRecord? foldAuthority;
    bool offered(
      String id,
      (AccountUpgrade, AccountDeviceList, DateTime) value,
    ) => _sameUpgrade(_pendingUpgrades[groupId]?[id], value);
    if (capable && !signed.confirmNewDevices) {
      for (final entry
          in (_pendingUpgrades[groupId] ?? const {}).entries.toList()) {
        final (upgrade, list, _) = entry.value;
        final x = signed.memberProfileFor(entry.key);
        final cert = list.deviceFor(entry.key);
        if (!sameGroup()) return;
        if (x == null ||
            cert == null ||
            cert.accountId != x.accountId ||
            cert.encryptionKeyBase64 != x.publicKeyBase64 ||
            cert.signingKeyBase64 != x.signingPublicKeyBase64 ||
            (cert.irohEndpointId ?? signingKeyHex(cert.signingKeyBase64)) !=
                x.irohEndpointId ||
            !signed.hasActiveMember(entry.key) ||
            next.memberAccounts.any((a) => a.accountId == upgrade.accountId) ||
            x.accountId != upgrade.accountId ||
            x.signingPublicKeyBase64 == null ||
            !await upgrade.verify(
              accountId: upgrade.accountId,
              deviceId: entry.key,
              pinnedDeviceSigningKeyBase64: x.signingPublicKeyBase64!,
            ) ||
            !await list.verify(upgrade.accountKeyBase64)) {
          continue;
        }
        final held = foldAuthority ??= await history.currentMembership(groupId);
        if (!sameGroup()) return;
        if (!offered(entry.key, entry.value)) continue;
        final admission = held?.admissions[entry.key];
        final role = signed.roleFor(entry.key);
        if (held == null || admission == null || role == null) continue;
        // A list that names a device some other member holds is not folded
        // (it would be refused, and a refused record must never be stored).
        final taken = _claimedDevices(next, exceptAccountId: null);
        if (list.devices.any(
          (cert) => cert.deviceId != entry.key && taken.contains(cert.deviceId),
        )) {
          _pendingUpgrades[groupId]?.remove(entry.key);
          continue;
        }
        final digest = _pinnedLists.put(list);
        final privileged = role != GroupMemberRole.member;
        final room = 16 - next.activeMemberDeviceIds.length;
        final projected = privileged
            ? [x]
            : [
                x,
                for (final cert in list.devices)
                  if (cert.deviceId != entry.key) ?profileFromCert(cert),
              ].take(1 + (room < 0 ? 0 : room)).toList();
        next = next.copyWith(
          memberAccounts: [
            ...next.memberAccounts,
            GroupAccountMember(
              accountId: upgrade.accountId,
              accountKeyBase64: upgrade.accountKeyBase64,
              role: switch (role) {
                GroupMemberRole.owner => GroupAccountRole.owner,
                GroupMemberRole.admin => GroupAccountRole.admin,
                GroupMemberRole.moderator => GroupAccountRole.moderator,
                GroupMemberRole.member => GroupAccountRole.member,
              },
              listVersion: list.version,
              listDigest: digest,
              admission: admission,
              upgrade: upgrade.toJson(),
            ),
          ],
          memberDeviceIds: {
            ...next.memberDeviceIds,
            for (final p in projected) p.deviceId,
          }.toList(),
          memberProfiles: [
            for (final p in next.memberProfiles)
              if (p.deviceId != entry.key) p,
            ...projected,
          ],
        );
        view.offerVerified(list, accountKey: upgrade.accountKeyBase64);
        folds[entry.key] = entry.value;
        changed = true;
      }
    }
    // Devices a revoked author admitted after its cutoff leave with the
    // revocation (a stolen admin phone cannot leave an accomplice behind):
    // whoever they belong to can be added again by someone who looked.
    final reviewedEpoch = view.epoch;
    final revokedAdmissions = await history.devicesAdmittedByRevoked(groupId);
    if (!sameGroup() || reviewedEpoch != view.epoch) return;
    final leaving = {
      for (final id in revokedAdmissions)
        if (id != next.ownerDeviceId && next.hasActiveMember(id)) id,
    };
    if (leaving.isNotEmpty) {
      final goneAccounts = {
        for (final id in leaving)
          if (next.memberAccounts.any(
            (e) => e.accountId == next.memberProfileFor(id)?.accountId,
          ))
            next.memberProfileFor(id)!.accountId,
      };
      // Devices of an account that stays are projected again by the loop
      // below when the account's list says so (then under this record).
      final gone = {
        ...leaving,
        for (final p in next.memberProfiles)
          if (goneAccounts.contains(p.accountId)) p.deviceId,
      };
      final stays = {
        for (final id in leaving)
          if (next.accountOf(id) != null &&
              !goneAccounts.contains(next.accountOf(id)!.accountId))
            id,
      };
      next = _withoutDevices(next, gone).copyWith(
        memberAccounts: [
          for (final e in next.memberAccounts)
            if (!goneAccounts.contains(e.accountId)) e,
        ],
        removedDeviceIds: [
          ...next.removedDeviceIds,
          for (final id in gone)
            if (!stays.contains(id)) id,
        ],
      );
      changed = true;
    }
    // Re-pins: newer lists, revocations, and the 24 hour wake.
    final entries = <GroupAccountMember>[];
    final promotions = <(GroupAccountMember, DeviceCert, DateTime)>[];
    final epoch = view.epoch;
    for (final entry in next.memberAccounts) {
      final current = view.current(entry.accountId);
      var updated = entry;
      final compromised = view.compromisedWith(entry, _pinnedLists);
      if (current == null || compromised) {
        if (compromised) {
          final drop = next.memberProfiles
              .where((p) => p.accountId == entry.accountId)
              .map((p) => p.deviceId)
              .where((id) => id != next.ownerDeviceId)
              .toSet();
          if (drop.isNotEmpty) {
            next = _withoutDevices(next, drop);
            changed = true;
          }
        }
        entries.add(updated);
        continue;
      }
      final pinned = _pinnedLists.get(entry.listDigest);
      if (signed.memberAccounts.contains(entry) &&
          !view.canPinCurrent(entry, _pinnedLists)) {
        entries.add(updated);
        continue;
      }
      // A list that names a device another member holds is not pinned: the
      // record would be refused. The claimant is ignored by the view.
      final taken = _claimedDevices(next, exceptAccountId: entry.accountId);
      if (current.devices.any((c) => taken.contains(c.deviceId))) {
        entries.add(updated);
        continue;
      }
      final effective = {
        for (final c in view.effectiveCerts(
          entry,
          confirmNewDevices: next.confirmNewDevices,
          pins: _pinnedLists,
        ))
          c.deviceId: c,
      };
      final active = next.activeMemberDeviceIds.toSet();
      final projectedIds = {
        for (final p in next.memberProfiles)
          if (p.accountId == entry.accountId &&
              active.contains(p.deviceId))
            p.deviceId,
      };
      final delayed =
          signed.confirmNewDevices && entry.role != GroupAccountRole.member;
      if (delayed) {
        // A revocation or another sibling may also trigger a re-pin. Do not
        // carry an approval onto new keys, even for an unprojected device.
        final approved = {
          for (final pin
              in _pinnedLists.pinnedListFor(entry)?.devices ??
                  const <DeviceCert>[])
            pin.deviceId: pin,
        };
        if (effective.values.any(
          (cert) => !matchesGroupDevicePin(cert, approved[cert.deviceId]),
        )) {
          entries.add(updated);
          continue;
        }
      }
      // An elevated role waits a full day even when the certificate
      // already permits ordinary messages or was pinned during that wait.
      final plan = GroupAuthorityCore.ownerProjection(
        groupSize: active.length,
        ownerId: next.ownerDeviceId,
        projected: projectedIds,
        effective: effective.keys.toList(growable: false),
        role: entry.role,
        newerList: current.version > entry.listVersion,
        newRevocations: view.revoked(entry.accountId).any(
          (id) => pinned?.revoked.containsKey(id) != true,
        ),
        now: now,
        firstSeen: (id) => _deviceFirstSeen['$groupId|$id'],
      );
      if (plan == null) return;
      final due = plan.wakeAt;
      if (due != null && (wakeAt == null || due.isBefore(wakeAt))) {
        wakeAt = due;
      }
      if (!plan.pin) {
        entries.add(updated);
        continue;
      }
      // Revocation and compromise are read again at signing time.
      if (plan.removed.isNotEmpty) next = _withoutDevices(next, plan.removed);
      if (plan.added.isNotEmpty) {
        final profiles = [
          for (final id in plan.added)
            ?profileFromCert(
              effective[id]!,
              announced: _siblingAnnounces[groupId]?[id],
            ),
        ];
        if (entry.role != GroupAccountRole.member) {
          for (final profile in profiles) {
            final device = profile.deviceId;
            promotions.add((
              entry,
              effective[device]!,
              _deviceFirstSeen['$groupId|$device']!,
            ));
          }
        }
        next = next.copyWith(
          memberDeviceIds: [
            ...next.memberDeviceIds,
            for (final p in profiles) p.deviceId,
          ],
          memberProfiles: [...next.memberProfiles, ...profiles],
          adminDeviceIds: [
            ...next.adminDeviceIds,
            if (entry.role == GroupAccountRole.admin ||
                entry.role == GroupAccountRole.owner)
              for (final p in profiles) p.deviceId,
          ],
          moderatorDeviceIds: [
            ...next.moderatorDeviceIds,
            if (entry.role == GroupAccountRole.moderator)
              for (final p in profiles) p.deviceId,
          ],
        );
      }
      updated = entry.copyWith(
        listVersion: current.version,
        listDigest: _pinnedLists.put(current),
        approvedDeviceIds: [
          for (final id in entry.approvedDeviceIds)
            if (effective.containsKey(id)) id,
        ],
      );
      entries.add(updated);
      changed = true;
    }
    if (!changed) {
      if (wakeAt != null) {
        _scheduleOwnerWriter(groupId, after: wakeAt.difference(now));
      }
      if (signed.memberAccounts.isNotEmpty &&
          (_pendingUpgrades[groupId]?.isNotEmpty ?? false)) {
        await _retireFoldedUpgrades(group, me, beforePendingRead);
      }
      return;
    }
    // The per account rate limit: at most one record per window.
    final last = _lastOwnerRecordAt[groupId];
    if (last != null && now.difference(last) < _ownerRecordWindow) {
      _scheduleOwnerWriter(groupId, after: _ownerRecordWindow);
      return;
    }
    if (!sameGroup()) return;
    next = next.copyWith(
      memberAccounts: entries,
      membershipVersion: signed.membershipVersion + 1,
      updatedAt: now,
    );
    // A replacement offer arriving while a signed list is saved must be
    // reviewed on a fresh head. Only the exact proposal that the journal
    // accepts can consume the pending upgrade and the write allowance.
    void checkDecision(String head) {
      if (!sameGroup() ||
          !identical(_deviceListViews[groupId], view) ||
          view.epoch != epoch ||
          (folds.isNotEmpty && foldAuthority?.id != head) ||
          folds.entries.any((f) => !offered(f.key, f.value))) {
        throw StateError('The group changed meanwhile; try again.');
      }
      final at = _now().toUtc();
      for (final (entry, cert, first) in promotions) {
        if (_deviceFirstSeen['$groupId|${cert.deviceId}'] != first ||
            at.isBefore(first.add(_newAdminDeviceDelay)) ||
            _deviceIdentityConflicts(cert.deviceId, cert) ||
            _groupAccountKeyConflicts(entry)) {
          throw StateError('The approved device changed. Refresh the group.');
        }
      }
    }

    _persistPinnedLists();
    final stored = await _commitGroupChange(
      next,
      validateDecision: checkDecision,
    );
    if (!sameOwner()) return;
    _lastOwnerRecordAt[groupId] = now;
    for (final entry in folds.entries) {
      if (offered(entry.key, entry.value) &&
          stored.memberAccounts.any(
            (account) =>
                account.accountId == entry.value.$1.accountId &&
                mapEquals(account.upgrade, entry.value.$1.toJson()),
          )) {
        _pendingUpgrades[groupId]?.remove(entry.key);
      }
    }
    await _persist('Updated the devices of ${stored.title}.');
    if (!sameOwner() || !identical(stored, _groupById(groupId))) return;
    final targets = next.activeMemberDeviceIds
        .followedBy(signed.activeMemberDeviceIds)
        .toSet()
        .where((id) => id != me.deviceId)
        .toList();
    await _sendGroupMembershipUpdate(
      stored,
      targetDeviceIds: targets,
      reason: 'devices',
    );
    if (wakeAt != null) {
      _scheduleOwnerWriter(groupId, after: wakeAt.difference(now));
    }
  }

  /// Check before preparing. Consume the window only on a durable merge.
  bool _mergeDue(String groupId, {bool note = true}) {
    final now = _now().toUtc();
    final last = _lastMergeAt[groupId];
    if (last != null && now.difference(last) < _ownerRecordWindow) {
      return false;
    }
    if (!note) return true;
    while (_lastMergeAt.length >= 64 && !_lastMergeAt.containsKey(groupId)) {
      _lastMergeAt.remove(_lastMergeAt.keys.first);
    }
    _lastMergeAt[groupId] = now;
    return true;
  }

  /// The owner's app resolves a fork of the signed membership (two records
  /// on the same parent, say a sibling's revocation pin and the owner's own
  /// record) with one record that has every head as a parent. The owner's
  /// writer then continues from there and re-pins what a losing branch had.
  Future<void> _mergeFork(String groupId, {bool incomingLeave = false}) async {
    final me = _snapshot.identity;
    final session = _contactApprovalOwner;
    final group = _groupById(groupId);
    if (_disposed ||
        session == null ||
        me == null ||
        group == null ||
        group.localRemovedAt != null ||
        group.isDissolved ||
        group.ownerDeviceId != me.deviceId ||
        !group.hasActiveMember(me.deviceId)) {
      return;
    }
    final history = _groupHistory;
    final view = _viewOf(groupId);
    final epoch = view.epoch;
    bool sameOwner() =>
        !_disposed &&
        identical(session, _contactApprovalOwner) &&
        identical(me, identity) &&
        identical(history, _groupHistoryService);
    bool current() =>
        sameOwner() &&
        identical(group, _groupById(groupId)) &&
        identical(view, _deviceListViews[groupId]) &&
        view.epoch == epoch;
    final merge = await history.ownerMerge(groupId, current: current);
    if (!current()) return;
    if (merge == null) {
      appendDebugLog('A split of the group could not be merged.');
      return;
    }
    _persistPinnedLists();
    final stored = await _commitGroupChange(
      merge.group.copyWith(updatedAt: _now().toUtc()),
      merge: merge,
      persistSigned: incomingLeave
          ? (stored, proofId) => _reserveSignedMembership(
              stored,
              proofId: proofId,
              targetDeviceIds: {
                ...stored.activeMemberDeviceIds,
                ...merge.members,
              },
              reason: 'devices',
              status: 'Resolved a split of ${stored.title}.',
            )
          : null,
    );
    if (!sameOwner()) return;
    _mergeDue(groupId);
    if (incomingLeave) {
      _scheduleOwnerWriter(groupId);
      return;
    }
    await _persist('Resolved a split of ${stored.title}.');
    if (!sameOwner() || !identical(stored, _groupById(groupId))) return;
    await _sendGroupMembershipUpdate(
      stored,
      targetDeviceIds: {
        ...stored.activeMemberDeviceIds,
        ...merge.members,
      }.where((id) => id != me.deviceId).toList(),
      reason: 'devices',
    );
    _scheduleOwnerWriter(groupId);
  }

  /// Device ids that members other than [exceptAccountId] hold: device-only
  /// members, projected devices, and the devices the lists the record pins
  /// for other accounts name. Only what the signed record pins counts, as
  /// in the validator (R6): a list another account merely published could
  /// otherwise name a device of this one and block every record for it,
  /// revocation pins included. A list that names a device an earlier holder
  /// has is the later claimant's problem and is not pinned (its own check).
  Set<String> _claimedDevices(
    GroupRecord signed, {
    required String? exceptAccountId,
  }) {
    final ownProjected = {
      for (final p in signed.memberProfiles)
        if (exceptAccountId != null && p.accountId == exceptAccountId)
          p.deviceId,
    };
    final taken = <String>{
      for (final id in signed.memberDeviceIds)
        if (!ownProjected.contains(id)) id,
      if (!ownProjected.contains(signed.ownerDeviceId)) signed.ownerDeviceId,
      ...signed.removedDeviceIds,
    };
    for (final other in signed.memberAccounts) {
      if (other.accountId == exceptAccountId) continue;
      final list = _pinnedLists.get(other.listDigest);
      if (list != null) taken.addAll(list.devices.map((c) => c.deviceId));
    }
    return taken;
  }

  /// Signs [candidate] and has the signed history accept it, then stores it.
  /// In a group with member accounts a record must never be stored ahead of
  /// the history (the next record would then fail on its version), so a
  /// refusal throws and leaves the stored group as it is. Groups without
  /// accounts keep their older path.
  Future<GroupRecord> _commitGroupChange(
    GroupRecord given, {
    void Function(String head)? validateDecision,
    GroupDeputyClaim? deputy,
    GroupOwnerMerge? merge,
    Future<void> Function(GroupRecord stored, String proofId)? persistSigned,
  }) async {
    // The profiles the wire copy will carry are the ones that are signed.
    final before = _groupById(given.groupId);
    final refreshed = _refreshGroupMemberProfiles(given);
    final candidate = before == null
        ? refreshed
        : GroupMembershipHistory.retainFormerProfiles(refreshed, [before]);
    final accounts =
        candidate.memberAccounts.isNotEmpty ||
        (before?.memberAccounts.isNotEmpty ?? false);
    String? proofId;
    if (accounts || merge != null || persistSigned != null) {
      final history = _groupHistory;
      final owner = _contactApprovalOwner;
      void validatePublication() {
        if (_disposed ||
            owner == null ||
            !identical(owner, _contactApprovalOwner) ||
            !identical(history, _groupHistoryService) ||
            before == null) {
          throw StateError('The group changed meanwhile; try again.');
        }
        if (!identical(before, _groupById(candidate.groupId))) {
          throw _GroupPublicationChanged();
        }
      }

      final proof = await history.prepareMembership(
        candidate,
        validateDecision: validateDecision,
        deputy: deputy,
        merge: merge,
        validatePublication: validatePublication,
      );
      if (proof == null) {
        throw StateError('This group change could not be signed.');
      }
      validatePublication();
      proofId = proof.eventId;
    }
    _upsertGroup(candidate);
    final stored = _groupById(candidate.groupId)!;
    if (persistSigned != null) await persistSigned(stored, proofId!);
    return stored;
  }

  GroupRecord _withoutDevices(GroupRecord group, Set<String> drop) =>
      group.copyWith(
        memberDeviceIds: [
          for (final id in group.memberDeviceIds)
            if (!drop.contains(id)) id,
        ],
        memberProfiles: [
          for (final p in group.memberProfiles)
            if (!drop.contains(p.deviceId)) p,
        ],
        adminDeviceIds: [
          for (final id in group.adminDeviceIds)
            if (!drop.contains(id)) id,
        ],
        moderatorDeviceIds: [
          for (final id in group.moderatorDeviceIds)
            if (!drop.contains(id)) id,
        ],
      );

  ({
    _GroupDeviceBinding binding,
    GroupRecord group,
    IdentityRecord me,
    DeviceListView view,
    GroupAccountMember entry,
    AccountDeviceList current,
  })
  _pendingGroupDevice(String groupId, String deviceId) {
    final me = _requireIdentity();
    final group = _requireGroup(groupId);
    if (!group.confirmNewDevices || !group.canAddMembers(me.deviceId)) {
      throw ArgumentError('Only an admin can decide on new devices.');
    }
    final view = _viewOf(groupId);
    GroupAccountMember? entry;
    DeviceCert? cert;
    for (final candidate in group.memberAccounts) {
      for (final pending in view.pendingCerts(candidate, pins: _pinnedLists)) {
        if (pending.deviceId == deviceId) {
          // A device ID alone cannot distinguish competing signed claims.
          if (cert != null) {
            throw ArgumentError('More than one pending device has this ID.');
          }
          entry = candidate;
          cert = pending;
        }
      }
    }
    if (entry == null || cert == null) {
      throw ArgumentError('That device is not waiting for approval.');
    }
    if (entry.role != GroupAccountRole.member &&
        group.ownerDeviceId != me.deviceId) {
      throw ArgumentError('Only the owner decides on an admin account.');
    }
    final signed = group.signedView;
    final current = view.current(entry.accountId)!;
    final owner = _contactApprovalOwner;
    if (_disposed ||
        owner == null ||
        signed.memberDeviceIds.contains(deviceId) ||
        !view.canPinCurrent(entry, _pinnedLists) ||
        _deviceIdentityConflicts(deviceId, cert) ||
        _groupAccountKeyConflicts(entry)) {
      throw StateError('The pending device changed. Refresh the group.');
    }
    return (
      binding: (
        session: owner,
        actorId: me.deviceId,
        actorAccountId: me.accountId,
        actorKey: me.publicKeyBase64,
        actorSigningKey: me.signingPublicKeyBase64,
        groupId: groupId,
        membershipVersion: group.membershipVersion,
        confirmNewDevices: group.confirmNewDevices,
        accountId: entry.accountId,
        accountKey: entry.accountKeyBase64,
        role: entry.role,
        pinnedVersion: entry.listVersion,
        pinnedDigest: entry.listDigest,
        epoch: view.epoch,
        offeredVersion: current.version,
        offeredDigest: deviceListDigest(current),
        certificate: cert,
      ),
      group: group,
      me: me,
      view: view,
      entry: entry,
      current: current,
    );
  }

  /// A reviewed pin can include both an incoming device and a revocation.
  /// Only that account's signed projection can be changed by its list.
  Set<String> _revokedProjection(
    GroupRecord signed,
    GroupAccountMember entry,
    AccountDeviceList list,
  ) {
    if (list.revoked.isEmpty) return const {};
    final drop = {
      for (final id in signed.activeMemberDeviceIds)
        if (list.revoked.containsKey(id) &&
            signed.accountOf(id)?.accountId == entry.accountId)
          id,
    };
    if (drop.contains(signed.ownerDeviceId)) {
      throw StateError('The group owner changed. Refresh the group.');
    }
    return drop;
  }

  Future<GroupDeviceReview> reviewAccountDevice({
    required String groupId,
    required String deviceId,
  }) async {
    final pending = _pendingGroupDevice(groupId, deviceId);
    final history = _groupHistory;
    final head = await history.reviewMembershipHead(pending.group);
    if (head == null ||
        !identical(history, _groupHistoryService) ||
        !identical(pending.group, _groupById(groupId)) ||
        pending.binding != _pendingGroupDevice(groupId, deviceId).binding) {
      throw StateError('The pending device changed. Refresh the group.');
    }
    return GroupDeviceReview._(pending.binding, head);
  }

  /// Convenience for immediate, non-interactive controller tests only.
  @visibleForTesting
  Future<void> decideAccountDevice({
    required String groupId,
    required String deviceId,
    required bool approve,
  }) async => decideReviewedAccountDevice(
    await reviewAccountDevice(groupId: groupId, deviceId: deviceId),
    approve: approve,
  );

  Future<void> decideReviewedAccountDevice(
    GroupDeviceReview review, {
    required bool approve,
  }) async {
    if (!identical(_contactApprovalOwner, review._binding.session)) {
      throw StateError('The pending device changed. Refresh the group.');
    }
    final groupId = review.groupId;
    final cert = review.certificate;
    final deviceId = cert.deviceId;
    final pending = _pendingGroupDevice(groupId, deviceId);
    if (review._binding != pending.binding) {
      throw StateError('The pending device changed. Refresh the group.');
    }
    final (:group, :me, :entry, :current, :view, :binding) = pending;
    final signed = group.signedView;
    final history = _groupHistory;
    final owner = binding.session;
    final epoch = binding.epoch;
    bool sameClaim() {
      final local = identity;
      return !_disposed &&
          identical(owner, _contactApprovalOwner) &&
          identical(history, _groupHistoryService) &&
          local?.deviceId == me.deviceId &&
          local?.accountId == me.accountId &&
          local?.signingPublicKeyBase64 == me.signingPublicKeyBase64 &&
          local?.publicKeyBase64 == me.publicKeyBase64 &&
          identical(view, _deviceListViews[groupId]) &&
          view.epoch == epoch &&
          identical(view.current(entry.accountId), current) &&
          !_deviceIdentityConflicts(deviceId, cert) &&
          !_groupAccountKeyConflicts(entry);
    }

    void validateDecision(String? head) {
      if (head != review._head ||
          !sameClaim() ||
          !identical(_groupById(groupId), group) ||
          !group.confirmNewDevices ||
          !group.canAddMembers(me.deviceId) ||
          signed.memberDeviceIds.contains(deviceId)) {
        throw StateError('The pending device changed. Refresh the group.');
      }
    }

    // Reject a replaced history head before changing any pins. The writer
    // will repeat the same check after its own asynchronous work.
    validateDecision(await history.reviewMembershipHead(group));
    final revoked = _revokedProjection(signed, entry, current);
    var next = revoked.isEmpty ? signed : _withoutDevices(signed, revoked);
    final approved = [
      for (final id in entry.approvedDeviceIds)
        if (!current.revoked.containsKey(id)) id,
    ];
    final delayed = approve && entry.role != GroupAccountRole.member;
    GroupAccountMember updated;
    if (approve) {
      final profile = profileFromCert(
        cert,
        announced: _siblingAnnounces[groupId]?[deviceId],
      );
      if (profile == null || next.activeMemberDeviceIds.length >= 16) {
        throw StateError('This device cannot be added to the group.');
      }
      final projected = next.copyWith(
        memberDeviceIds: [...next.memberDeviceIds, deviceId],
        memberProfiles: [...next.memberProfiles, profile],
      );
      if (!delayed) {
        next = projected;
      } else {
        // A projected device must have its account role. Leave this one
        // list-only (member access) until the ordinary owner writer is due.
        // Preserve the capability and identity requirements of projection.
        final candidate = _refreshGroupMemberProfiles(projected);
        final known = candidate.memberProfileFor(deviceId);
        if (known == null ||
            known.accountId != entry.accountId ||
            known.publicKeyBase64 != cert.encryptionKeyBase64 ||
            known.signingPublicKeyBase64 != cert.signingKeyBase64 ||
            (entry.role != GroupAccountRole.moderator &&
                !known.featureCapabilities.contains(
                  ApplicationCapability.groupAccountsV1,
                )) ||
            _claimedDevices(
              signed,
              exceptAccountId: entry.accountId,
            ).contains(deviceId)) {
          throw StateError('This device cannot be added to the group.');
        }
      }
      updated = entry.copyWith(
        listVersion: current.version,
        listDigest: _pinnedLists.put(current),
        approvedDeviceIds: [...approved, deviceId],
      );
    } else {
      updated = entry.copyWith(
        listVersion: current.version,
        listDigest: _pinnedLists.put(current),
        approvedDeviceIds: approved,
        excludedDeviceIds: [...entry.excludedDeviceIds, deviceId],
      );
    }
    next = next.copyWith(
      memberAccounts: [
        for (final held in next.memberAccounts)
          held.accountId == entry.accountId ? updated : held,
      ],
      membershipVersion: signed.membershipVersion + 1,
      updatedAt: _now(),
    );
    if (delayed) {
      // A pending ID's earlier observation need not refer to these keys.
      // Persist a fresh delay before the journal can accept this approval,
      // including when the approved list was already in the vault.
      _deviceFirstSeen['$groupId|$deviceId'] = _now().toUtc();
      await _savePinnedListsNow();
      validateDecision(review._head);
    } else {
      _persistPinnedLists();
    }
    final stored = await _commitGroupChange(
      next,
      validateDecision: validateDecision,
    );
    // Import marks the list pinned. Keep that mark in the ordinary save so
    // restart can resolve the approved sibling before the journal reopens.
    if (delayed) _persistPinnedLists();
    await _persist('Decided on a new device in ${next.title}.');
    if (!sameClaim() || !identical(_groupById(groupId), stored)) return;
    if (delayed) _scheduleOwnerWriter(groupId);
    await _sendGroupMembershipUpdate(
      stored,
      targetDeviceIds: [
        ...next.activeMemberDeviceIds.where((id) => id != me.deviceId),
        if (delayed) deviceId,
      ],
      reason: 'devices',
    );
  }

  /// Enabling confirmation approves every current device. Disabling it
  /// must not silently approve any outstanding requests. Both actions are
  /// bound to the exact membership and verified lists the owner saw.
  Future<void> setConfirmNewDevices(String groupId, bool on) async {
    final me = _requireIdentity();
    final group = _requireGroup(groupId);
    if (group.ownerDeviceId != me.deviceId) {
      throw ArgumentError('Only the group owner changes this.');
    }
    if (group.confirmNewDevices == on) return;
    final signed = group.signedView;
    final view = _viewOf(groupId);
    final history = _groupHistory;
    final session = _contactApprovalOwner;
    final epoch = view.epoch;
    bool sameClaim() =>
        !_disposed &&
        session != null &&
        identical(session, _contactApprovalOwner) &&
        identical(history, _groupHistoryService) &&
        identical(identity, me) &&
        identical(view, _deviceListViews[groupId]) &&
        view.epoch == epoch;
    void checkLists() {
      if (!sameClaim() ||
          !identical(group, _groupById(groupId)) ||
          group.localRemovedAt != null ||
          !group.hasActiveMember(me.deviceId)) {
        throw StateError('The group changed meanwhile; try again.');
      }
      for (final entry in signed.memberAccounts) {
        if (!view.canPinCurrent(entry, _pinnedLists) ||
            _groupAccountKeyConflicts(entry) ||
            view.current(entry.accountId)!.devices.any(
              (cert) => _deviceIdentityConflicts(cert.deviceId, cert),
            )) {
          throw StateError('The account devices changed. Refresh the group.');
        }
        if (!on && view.pendingCerts(entry, pins: _pinnedLists).isNotEmpty) {
          throw StateError('Review pending devices before turning off approval.');
        }
      }
    }

    checkLists();
    final head = signed.memberAccounts.isEmpty
        ? null
        : await history.reviewMembershipHead(group);
    void validateDecision(String? currentHead) {
      if (head == null || head != currentHead) {
        throw StateError('The group changed meanwhile; try again.');
      }
      checkLists();
    }

    if (signed.memberAccounts.isNotEmpty) validateDecision(head);
    final entries = <GroupAccountMember>[];
    final revoked = <String>{};
    for (final entry in signed.memberAccounts) {
      final current = view.current(entry.accountId)!;
      revoked.addAll(_revokedProjection(signed, entry, current));
      entries.add(
        entry.copyWith(
          listVersion: current.version,
          listDigest: _pinnedLists.put(current),
          approvedDeviceIds: [
            if (on)
              for (final cert in current.devices)
                if (!view.revoked(entry.accountId).contains(cert.deviceId) &&
                    !entry.excludedDeviceIds.contains(cert.deviceId))
                  cert.deviceId,
          ],
        ),
      );
    }
    // Devices not projected yet are approved with the switch; they join the
    // projection through the owner's next record.
    final base = revoked.isEmpty ? signed : _withoutDevices(signed, revoked);
    final next = base.copyWith(
      confirmNewDevices: on,
      memberAccounts: entries,
      membershipVersion: signed.membershipVersion + 1,
      updatedAt: _now(),
    );
    _persistPinnedLists();
    final stored = await _commitGroupChange(
      next,
      validateDecision: head == null ? null : validateDecision,
    );
    if (head != null) _persistPinnedLists();
    await _persist('Changed device confirmation in ${next.title}.');
    if (!sameClaim() || !identical(_groupById(groupId), stored)) return;
    await _sendGroupMembershipUpdate(
      stored,
      targetDeviceIds: next.activeMemberDeviceIds
          .where((id) => id != me.deviceId)
          .toList(growable: false),
      reason: 'devices',
    );
    _scheduleOwnerWriter(groupId);
  }

  /// An admin or the owner removes a member account (all its devices).
  Future<void> _removeAccountMember(GroupRecord group, String deviceId) async {
    final me = _requireIdentity();
    final entry = group.accountOf(deviceId);
    if (entry == null) return;
    final allowed = switch (entry.role) {
      GroupAccountRole.owner => false,
      GroupAccountRole.admin => group.ownerDeviceId == me.deviceId,
      _ => group.canAddMembers(me.deviceId),
    };
    if (!allowed) {
      throw ArgumentError('You do not have permission to remove that member.');
    }
    final signed = group.signedView;
    final gone = {
      for (final p in signed.memberProfiles)
        if (p.accountId == entry.accountId) p.deviceId,
    };
    final next = _withoutDevices(signed, gone).copyWith(
      memberAccounts: [
        for (final held in signed.memberAccounts)
          if (held.accountId != entry.accountId) held,
      ],
      removedDeviceIds: [...signed.removedDeviceIds, ...gone],
      membershipVersion: signed.membershipVersion + 1,
      updatedAt: _now(),
    );
    await _commitGroupChange(_refreshGroupMemberProfiles(next));
    await _persist('Removed a member from ${next.title}.');
    await _sendGroupMembershipUpdate(
      _groupById(group.groupId)!,
      targetDeviceIds: [
        ...next.activeMemberDeviceIds.where((id) => id != me.deviceId),
        ...gone,
      ],
      reason: 'remove_member',
    );
  }

  /// The owner gives a member account a role; every projected device of it
  /// follows (devices that are not projected yet get it when they are).
  Future<void> _setAccountRole(
    GroupRecord group,
    String deviceId,
    GroupMemberRole role,
  ) async {
    final me = _requireIdentity();
    final entry = group.accountOf(deviceId);
    if (entry == null || entry.role == GroupAccountRole.owner) return;
    final target = switch (role) {
      GroupMemberRole.admin => GroupAccountRole.admin,
      GroupMemberRole.moderator => GroupAccountRole.moderator,
      _ => GroupAccountRole.member,
    };
    if (target == entry.role) return;
    final signed = group.signedView;
    final devices = {
      for (final p in signed.memberProfiles)
        if (p.accountId == entry.accountId &&
            signed.hasActiveMember(p.deviceId))
          p.deviceId,
    };
    final next = signed.copyWith(
      memberAccounts: [
        for (final held in signed.memberAccounts)
          held.accountId == entry.accountId
              ? held.copyWith(role: target)
              : held,
      ],
      adminDeviceIds: [
        ...signed.adminDeviceIds.where((id) => !devices.contains(id)),
        if (target == GroupAccountRole.admin) ...devices,
      ],
      moderatorDeviceIds: [
        ...signed.moderatorDeviceIds.where((id) => !devices.contains(id)),
        if (target == GroupAccountRole.moderator) ...devices,
      ],
      membershipVersion: signed.membershipVersion + 1,
      updatedAt: _now(),
    );
    await _commitGroupChange(_refreshGroupMemberProfiles(next));
    await _persist('Updated a member of ${next.title}.');
    await _sendGroupMembershipUpdate(
      _groupById(group.groupId)!,
      targetDeviceIds: next.activeMemberDeviceIds
          .where((id) => id != me.deviceId)
          .toList(growable: false),
      reason: 'role_change',
    );
  }

  /// Only the owner signs a leave, at the version following the signed
  /// head. Concurrent leaves may advance it. Only retry against the same
  /// admission, with the original owner, account and sender.
  Future<void> _recordDeparture(
    GroupRecord original,
    String deviceId,
    DateTime at, {
    String? expectedAdmission,
    Future<void> Function()? afterGrant,
  }) async {
    final id = original.groupId;
    final session = _contactApprovalOwner;
    final me = _snapshot.identity;
    final entry = original.accountOf(deviceId);
    final sender = original.memberProfileFor(deviceId);
    if (_disposed ||
        session == null ||
        me == null ||
        sender == null ||
        original.ownerDeviceId != me.deviceId ||
        deviceId == me.deviceId ||
        entry?.role == GroupAccountRole.owner) {
      return;
    }
    final history = _groupHistory;
    final generation = _contactApprovalGeneration;
    bool sameOwner() =>
        _sameGroupWriterSession(me, generation, session, history);

    final originalGrant = await history.departureAuthority(
      id,
      deviceId,
      entry?.accountId,
    );
    if (originalGrant == null || !sameOwner()) return;
    if (expectedAdmission != null && originalGrant.grant != expectedAdmission) {
      return;
    }
    if (afterGrant != null) await afterGrant();
    for (var attempt = 0; attempt < 4; attempt++) {
      if (!sameOwner()) return;
      var committed = false;
      try {
        var current = attempt == 0 && afterGrant == null
            ? originalGrant
            : await history.departureAuthority(id, deviceId, entry?.accountId);
        if (!sameOwner() || current?.grant != originalGrant.grant) return;
        // A leave during a fork is recorded after the merge, if all
        // effective branches still grant the member that admission.
        if (current!.head == null) {
          await _mergeFork(id, incomingLeave: true);
          if (!sameOwner()) return;
          current = await history.departureAuthority(
            id,
            deviceId,
            entry?.accountId,
          );
          if (!sameOwner() || current?.grant != originalGrant.grant) return;
        }
        final head = current!.head;
        if (head == null) return;
        final live = _groupById(id);
        final holder = live?.accountOf(deviceId);
        final peer = live?.memberProfileFor(deviceId);
        if (live == null ||
            live.localRemovedAt != null ||
            live.isDissolved ||
            live.ownerDeviceId != me.deviceId ||
            !live.hasActiveMember(me.deviceId) ||
            !live.hasActiveMember(deviceId) ||
            holder?.role == GroupAccountRole.owner ||
            holder?.accountId != entry?.accountId ||
            holder?.accountKeyBase64 != entry?.accountKeyBase64 ||
            peer == null ||
            peer.accountId != sender.accountId ||
            peer.publicKeyBase64 != sender.publicKeyBase64 ||
            peer.signingPublicKeyBase64 != sender.signingPublicKeyBase64) {
          return;
        }
        final view = _viewOf(id);
        final epoch = view.epoch;
        final signed = live.signedView;
        final removed = entry == null
            ? {deviceId}
            : {
                for (final p in signed.memberProfiles)
                  if (p.accountId == entry.accountId &&
                      signed.hasActiveMember(p.deviceId))
                    p.deviceId,
              };
        final next = _withoutDevices(signed, removed).copyWith(
          memberAccounts: [
            for (final held in signed.memberAccounts)
              if (held.accountId != entry?.accountId) held,
          ],
          removedDeviceIds: {...signed.removedDeviceIds, ...removed}.toList(),
          membershipVersion: signed.membershipVersion + 1,
          updatedAt: at,
        );
        final signingOwner = identity;
        await _commitGroupChange(
          next,
          // A concurrent leave can remove the final account. This leave
          // was received under the signed grant and must still follow it.
          persistSigned: (stored, proofId) async {
            committed = true;
            if (!sameOwner()) return;
            await _reserveSignedMembership(
              stored,
              proofId: proofId,
              targetDeviceIds: {
                ...stored.activeMemberDeviceIds,
                if (entry == null)
                  deviceId
                else
                  for (final member in live.activeMemberDeviceIds)
                    if (live.accountOf(member)?.accountId == entry.accountId)
                      member,
              },
              reason: 'member_left',
              status: '${entry?.accountId ?? deviceId} left ${stored.title}.',
            );
          },
          validateDecision: (parent) {
            if (parent != head ||
                !sameOwner() ||
                !identical(signingOwner, identity) ||
                !identical(live, _groupById(id)) ||
                !identical(view, _deviceListViews[id]) ||
                view.epoch != epoch) {
              throw StateError('The group changed meanwhile; try again.');
            }
          },
        );
        return;
      } on StateError {
        if (!sameOwner()) return;
        if (committed || attempt == 3) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 20 * (attempt + 1)));
      }
    }
  }

  /// Accounts mode needs an owner and admins that know accounts.
  bool _groupAcceptsAccounts(GroupRecord group) {
    bool capable(String id) =>
        group
            .memberProfileFor(id)
            ?.featureCapabilities
            .contains(ApplicationCapability.groupAccountsV1) ==
        true;
    return capable(group.ownerDeviceId) && group.adminDeviceIds.every(capable);
  }

  void _clearGroupAccountState() {
    _retireGroupAccountRuntime();
    _deviceListViews.clear();
    _deviceFirstSeenStore.clear();
    _pinnedLists.clear();
  }

  // Even the same profile gets a new coordinator on reload. Retire queued
  // work before closing the old one, keeping its pins until writes drain.
  void _retireGroupAccountRuntime() {
    for (final timer in _groupWriterTimers.values) {
      timer.cancel();
    }
    _groupWriterTimers.clear();
    for (final timer in _groupDeputyTimers.values) {
      timer.cancel();
    }
    _groupDeputyTimers.clear();
    for (final timer in [..._passOnTimers.values, ..._haveTimers.values]) {
      timer.cancel();
    }
    _passOnTimers.clear();
    _haveTimers.clear();
    _passOnQueue.clear();
    _haveQueue.clear();
    _haveFrom.clear();
    _catchUpNeeded.clear();
    _siblingAnnounces.clear();
    _pendingUpgrades.clear();
    _groupResolutions.clear();
    _lastOwnerRecordAt.clear();
    _lastMergeAt.clear();
    _announcing.clear();
    _groupAnnouncementBacklog.retire();
    _announcedFor.clear();
    _clearPendingJoins();
    _replayingSiblings.clear();
    _siblingReplay.clear();
    _siblingAnnounceAt.clear();
  }
}

part of 'messenger_controller.dart';

final class _ProfileBroadcasts {
  final contacts = ProfileBroadcast<ContactRecord>(ProfileAudience.contacts);
  final refusals = ProfileBroadcast<ContactRecord>(ProfileAudience.refusals);
  final groups = ProfileBroadcast<GroupRecord>(ProfileAudience.groups);
  final windows = <String, _GroupProfileWindow>{};

  void retire() {
    contacts.retire();
    refusals.retire();
    groups.retire();
    for (final window in windows.values) {
      window.timer?.cancel();
    }
    windows.clear();
  }
}

final class _GroupProfileWindow {
  _GroupProfileWindow(this.createdAt);
  final DateTime createdAt;
  List<DateTime> attempts = const [];
  Timer? timer;
}

extension _ConversationProfileBroadcast on MessengerController {
  void _retireProfileBroadcasts() {
    _profileBroadcasts.retire();
    _profileBroadcasts = _ProfileBroadcasts();
  }

  ContactRecord? _broadcastRecipient(ContactRecord original) {
    if (!original.canSendOutbound) return null;
    final peer = _composePeer(original);
    return peer != null &&
            peer.canSendOutbound &&
            original.trustedAt == peer.trustedAt &&
            original.revivedAt == peer.revivedAt &&
            original.pairingRequestId == peer.pairingRequestId
        ? peer
        : null;
  }

  void _advertiseRefusalsToContacts() {
    final owner = appModeOwner;
    final me = identity;
    if (me == null || !conestActive || !_composeOwner(owner, me)) return;
    _profileBroadcasts.refusals.offer(_snapshot.contacts, (entry, _, current) {
      if (!conestActive || !_composeOwner(owner, me)) return null;
      final peer = _broadcastRecipient(entry);
      if (peer == null) return null;
      return _sendRouteUpdate(
        peer,
        requestReply: false,
        reason: 'content_refusals',
        stillCurrent: current,
      ).then<void>((_) {});
    });
  }

  void _advertiseProfileToContacts({bool withdrawing = false}) {
    final owner = appModeOwner;
    final me = identity;
    if (me == null || !conestActive || !_composeOwner(owner, me)) return;
    _profileBroadcasts.contacts.offer(
      _snapshot.contacts,
      (entry, withdraw, current) {
        if (!conestActive || !_composeOwner(owner, me)) return null;
        final peer = _broadcastRecipient(entry);
        if (peer == null) return null;
        return _sendReciprocalContactExchange(
          peer,
          recipientKnowsIdentity: true,
          withdrawing: withdraw,
          pairingStillCurrent: current,
        ).then<void>((_) {});
      },
      withdrawing: withdrawing,
      sharing: me.connectivity.shareIdentifyingCarriersWithGroups,
    );
    // A group with a non-contact member must not wait behind direct sends.
    _profileBroadcasts.groups.offer(_snapshot.groups, (entry, _, current) {
      if (entry.ownerDeviceId != me.deviceId ||
          entry.dissolvedAt != null ||
          entry.localRemovedAt != null ||
          !conestActive ||
          !_composeOwner(owner, me)) {
        return null;
      }
      return _sendGroupProfileRefresh(
        entry.groupId,
        createdAt: entry.createdAt,
      );
    });
  }

  void _deferGroupRefresh(
    String groupId,
    _GroupProfileWindow window,
    Duration wait,
  ) {
    window.timer ??= Timer(wait, () {
      if (!identical(_profileBroadcasts.windows[groupId], window)) return;
      window.timer = null;
      unawaited(
        _sendGroupProfileRefresh(
          groupId,
          force: true,
          createdAt: window.createdAt,
        ).catchError((Object _) {}),
      );
    });
  }

  /// Send the current member profiles under the same signed membership.
  /// Coalesce changes after three sends per minute and never transfer a
  /// pending timer or its timestamps across a profile or group recreation.
  Future<void> _sendGroupProfileRefresh(
    String groupId, {
    bool force = false,
    DateTime? createdAt,
  }) async {
    final owner = appModeOwner;
    final me = identity;
    final broadcasts = _profileBroadcasts;
    if (me == null || !conestActive || !_composeOwner(owner, me)) return;
    final group = _groupById(groupId);
    final windows = broadcasts.windows;
    if (group == null ||
        group.ownerDeviceId != me.deviceId ||
        group.dissolvedAt != null ||
        group.localRemovedAt != null) {
      windows.remove(groupId)?.timer?.cancel();
      return;
    }
    if (createdAt != null && createdAt != group.createdAt) return;
    var window = windows[groupId];
    if (window != null && window.createdAt != group.createdAt) {
      windows.remove(groupId)?.timer?.cancel();
      window = null;
    }
    final profiled = _refreshGroupMemberProfiles(group);
    final now = _now();
    final plan = profileWindow(
      now: now,
      attempts: window?.attempts ?? const [],
      revision: group.profileRevision,
      current: group.hasActiveMember(me.deviceId),
      changed: !force && !_sameGroupMemberProfiles(profiled, group),
      force: force,
    );
    if (plan == null) return;
    if (window == null) {
      // Deleted groups do not leave a growing throttle history.
      if (windows.length > _snapshot.groups.length + 32) {
        final live = {for (final entry in _snapshot.groups) entry.groupId};
        windows.removeWhere((id, old) {
          if (live.contains(id)) return false;
          old.timer?.cancel();
          return true;
        });
      }
      window = windows[groupId] = _GroupProfileWindow(group.createdAt);
    }
    window.attempts = plan.recent;
    if (plan.wait > Duration.zero) {
      _deferGroupRefresh(groupId, window, plan.wait);
      return;
    }
    window.timer?.cancel();
    window.timer = null;
    window.attempts.add(now);
    final refreshed = profiled.copyWith(
      profileRevision: group.profileRevision + 1,
      updatedAt: now,
    );
    _upsertGroup(refreshed);
    await _saveSnapshotSilently(notify: false);
    if (!identical(broadcasts, _profileBroadcasts) ||
        !_composeOwner(owner, me) ||
        !conestActive ||
        _groupById(groupId)?.profileRevision != refreshed.profileRevision) {
      return;
    }
    await _sendGroupMembershipUpdate(
      refreshed,
      targetDeviceIds: refreshed.activeMemberDeviceIds
          .where((deviceId) => deviceId != me.deviceId)
          .toList(growable: false),
      reason: 'member_capabilities',
    );
  }
}

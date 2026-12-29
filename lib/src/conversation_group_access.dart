part of 'messenger_controller.dart';

extension _ConversationGroupAccess on MessengerController {
  GroupAccess _groupAccessFor(
    GroupRecord group, {
    bool? hidden,
    bool newerMembership = false,
  }) {
    final me = identity;
    if (me == null) return GroupAccess.history;
    final via = group.mirroredVia;
    final active = group.hasActiveMember(me.deviceId);
    final gateway = !active && via != null && group.hasActiveMember(via);
    return groupAccess(
      hidden: hidden ?? group.localRemovedAt != null,
      dissolved: group.isDissolved,
      removed: group.removedDeviceIds.contains(me.deviceId),
      active: active,
      account: gateway && _hasGroupAccount(group),
      gatewayMember: gateway,
      gatewayLinked:
          gateway && ownDevices.any((device) => device.deviceId == via),
      newerMembership: newerMembership,
    );
  }

  bool _participatesInGroup(GroupRecord group) {
    final access = _groupAccessFor(group);
    return access == GroupAccess.member || access == GroupAccess.gateway;
  }

  // Local visibility never comes from the wire. Resolve the effective
  // account devices first, so that a suppressed device is not readmitted
  // by a projected member ID or a late profile refresh.
  GroupRecord _preserveGroupVisibility(
    GroupRecord? before,
    GroupRecord incoming, {
    required bool membershipUpdate,
  }) {
    final removed = before?.localRemovedAt;
    if (removed == null) {
      return incoming.localRemovedAt == null
          ? incoming
          : incoming.copyWith(clearLocalRemovedAt: true);
    }
    final access = _groupAccessFor(
      incoming,
      hidden: true,
      newerMembership:
          membershipUpdate &&
          incoming.membershipVersion > before!.membershipVersion,
    );
    if (access == GroupAccess.member) {
      return incoming.copyWith(clearLocalRemovedAt: true);
    }
    return incoming.localRemovedAt == removed
        ? incoming
        : incoming.copyWith(localRemovedAt: removed);
  }

  bool _groupChatHidden(String groupId) =>
      (_historyGroup(groupId) ?? _groupById(groupId))?.localRemovedAt != null;

  void _ensureVisibleGroupConversation(GroupRecord group) {
    if (_disposed || group.localRemovedAt != null) return;
    final source = _snapshot.conversations;
    final id = group.groupId;
    if (source.any((c) => c.kind == ConversationKind.group && c.id == id)) {
      return;
    }
    final owner = appModeOwner;
    final current = _groupById(id);
    if (owner == null || current == null || current.localRemovedAt != null) {
      return;
    }
    final at = _now();
    if (!identical(owner, appModeOwner) ||
        !identical(source, _snapshot.conversations) ||
        !identical(current, _groupById(id))) {
      return;
    }
    _snapshot = _snapshot.copyWith(
      conversations: [
        ...source,
        ConversationRecord(
          id: id,
          kind: ConversationKind.group,
          peerDeviceId: id,
          messages: const [],
          lastReadAt: at,
        ),
      ],
    );
  }

  Future<void> _removeGroupFromList(String groupId) async {
    final group = _requireGroup(groupId);
    final me = _requireIdentity();
    final owner = appModeOwner;
    if (owner == null) throw StateError('The profile is no longer active.');
    if (group.hasActiveMember(me.deviceId)) {
      throw ArgumentError('Leave the group before removing it from your list.');
    }
    bool matches(ConversationRecord chat) =>
        chat.kind == ConversationKind.group && chat.id == groupId;
    if (group.localRemovedAt != null && !_snapshot.conversations.any(matches)) {
      return;
    }
    final removedAt = group.localRemovedAt ?? _now();
    final hidden = group.copyWith(localRemovedAt: removedAt);
    bool current() =>
        identical(owner, appModeOwner) &&
        identity?.deviceId == me.deviceId &&
        identical(group, _groupById(groupId)) &&
        !group.hasActiveMember(me.deviceId);
    // Keep the membership history, scheduled entries and signed departure
    // obligations. Publish the hidden flag and removal of this exact chat
    // together, leaving the visible chat untouched on a failed write.
    await _publishVaultDecision(
      current: current,
      apply: (source) {
        final index = source.groups.indexOf(group);
        if (index < 0) throw StateError('The group changed. Review it again.');
        return source.copyWith(
          groups: [...source.groups]..[index] = hidden,
          conversations: [
            for (final chat in source.conversations)
              if (!matches(chat)) chat,
          ],
        );
      },
    );
    bool hiddenHere() =>
        identical(owner, appModeOwner) &&
        identical(hidden, _groupById(groupId));
    if (!hiddenHere()) return;
    _digestCache = null;
    _markConversationMutationForBatch();
    if (!hiddenHere()) return;
    _setTransientStatus('Removed group ${group.title} from your list.');
  }
}

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../conest_theme.dart';
import '../group_account_member.dart';
import '../group_accounts.dart';
import '../messenger_controller.dart';
import '../models.dart';
import 'localized_labels.dart';
import 'seal_avatar.dart';

/// The signed account roles and this device's view of group membership.
/// Device-only members and all membership actions stay in the device list.
class GroupAccountsSummary extends StatelessWidget {
  const GroupAccountsSummary({
    super.key,
    required this.group,
    required this.palette,
    this.controller,
    required this.status,
    required this.activeIds,
  });

  final GroupRecord group;
  final ConestPalette palette;
  final MessengerController? controller;
  final GroupResolution? status;
  final List<String> activeIds;

  @override
  Widget build(BuildContext context) {
    final strings = l10nOf(context);
    final current = status;
    // Never present a different snapshot's status or borrow a contact name.
    if (current == null || !identical(current.group, group)) {
      return Text(strings.groupAccountUnknown);
    }
    final conflicts = current.unverifiedAccountIds.toSet();
    final forks = current.compromisedAccountIds.toSet();
    final remaining = activeIds.toSet();
    final counts = <String, int>{};
    final names = <String, String>{};
    for (final profile in group.memberProfiles.followedBy(
      group.siblingProfiles,
    )) {
      if (!remaining.remove(profile.deviceId)) continue;
      final id = profile.accountId;
      counts[id] = (counts[id] ?? 0) + 1;
      final name = profile.displayName.trim();
      if (name.isNotEmpty) names.putIfAbsent(id, () => name);
    }
    final theme = Theme.of(context);
    final warning = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.error,
    );
    final source = controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          strings.groupAccountsHeading(group.memberAccounts.length),
          style: theme.textTheme.titleSmall,
        ),
        if (current.membershipConflict)
          Text(strings.groupMembershipConflict, style: warning)
        else
          Text(
            group.confirmNewDevices
                ? strings.groupDevicesNeedApproval
                : strings.groupDevicesAutomatic,
            style: theme.textTheme.bodySmall?.copyWith(color: palette.inkSoft),
          ),
        for (final (index, account) in group.memberAccounts.indexed) ...[
          const SizedBox(height: 8),
          _accountRow(
            context,
            index,
            account,
            name:
                conflicts.contains(account.accountId) ||
                    forks.contains(account.accountId)
                ? null
                : names[account.accountId],
            subtitle: [
              _roleLabel(context, account.role),
              strings.groupAccountDevices(counts[account.accountId] ?? 0),
            ].join(' · '),
            palette: palette,
          ),
          if (conflicts.contains(account.accountId))
            Text(strings.groupAccountConflict, style: warning),
          if (forks.contains(account.accountId))
            Text(strings.groupAccountFork, style: warning),
        ],
        if (current.unverifiedDeviceIds.isNotEmpty)
          Text(strings.groupUnverifiedDevices, style: warning),
        if (current.pendingDeviceIds.isNotEmpty) ...[
          Text(strings.groupAwaitingDevices),
          if (!current.membershipConflict &&
              source != null &&
              group.confirmNewDevices &&
              !group.isDissolved &&
              group.localRemovedAt == null &&
              source.canAddGroupMembers(group.groupId))
            _PendingDevices(
              key: ObjectKey(current),
              controller: source,
              status: current,
              palette: palette,
              names: names,
            ),
        ],
        const Divider(height: 24),
      ],
    );
  }
}

String _roleLabel(BuildContext context, GroupAccountRole role) =>
    groupRoleLabel(context, switch (role) {
      GroupAccountRole.owner => GroupMemberRole.owner,
      GroupAccountRole.admin => GroupMemberRole.admin,
      GroupAccountRole.moderator => GroupMemberRole.moderator,
      GroupAccountRole.member => GroupMemberRole.member,
    });

Widget _accountRow(
  BuildContext context,
  int index,
  GroupAccountMember account, {
  required String? name,
  required String subtitle,
  required ConestPalette palette,
}) => Row(
  children: [
    if (name != null) ...[
      SealAvatar(
        seed: account.accountId,
        label: name,
        palette: palette,
        size: 34,
      ),
      const SizedBox(width: 12),
    ],
    Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            name ?? l10nOf(context).groupAccountIndex(index + 1),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelLarge,
          ),
          Text(subtitle),
        ],
      ),
    ),
  ],
);

/// Each tap asks the controller about one pending claim. Only the matching
/// account's position survives the lookup, scoped to this resolution.
class _PendingDevices extends StatefulWidget {
  const _PendingDevices({
    super.key,
    required this.controller,
    required this.status,
    required this.palette,
    required this.names,
  });

  final MessengerController controller;
  final GroupResolution status;
  final ConestPalette palette;
  final Map<String, String> names;

  @override
  State<_PendingDevices> createState() => _PendingDevicesState();
}

class _PendingDevicesState extends State<_PendingDevices> {
  // One page per device ID, even if several accounts claim it. The controller
  // checks all original claims and refuses to attribute an ambiguous device.
  late final _devices = widget.status.pendingDeviceIds.toSet().toList(
    growable: false,
  );
  int? _page;
  int? _account;
  bool _loading = false;

  Future<void> _open(int page) async {
    if (_loading) return;
    final controller = widget.controller;
    final status = widget.status;
    final group = status.group;
    final actor = controller.identity;
    if (actor == null ||
        !identical(status, controller.groupAccountStatus(group.groupId))) {
      return;
    }
    setState(() {
      _page = page;
      _account = null;
      _loading = true;
    });
    int? index;
    try {
      final result = await controller.reviewAccountDevice(
        groupId: group.groupId,
        deviceId: _devices[page],
      );
      final match = group.memberAccounts.indexWhere(
        (account) =>
            account.accountId == result.accountId &&
            account.accountKeyBase64 == result.accountKeyBase64 &&
            account.role == result.role,
      );
      if (match >= 0 &&
          !status.unverifiedAccountIds.contains(result.accountId) &&
          !status.compromisedAccountIds.contains(result.accountId)) {
        index = match;
      }
    } catch (_) {
      // Neither the reason for a refusal nor an unverified claim is public.
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (identical(widget.controller, controller) &&
          identical(actor, controller.identity) &&
          identical(status, controller.groupAccountStatus(group.groupId))) {
        _account = index;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final strings = l10nOf(context);
    final page = _page;
    if (page == null) {
      return TextButton.icon(
        icon: const Icon(Icons.devices_outlined),
        label: Text(strings.groupViewPendingDevices),
        onPressed: () => _open(0),
      );
    }
    final total = _devices.length;
    final index = _account;
    final material = MaterialLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          strings.groupPendingDevicePage(page + 1, total),
          style: Theme.of(context).textTheme.titleSmall,
        ),
        if (_loading)
          const LinearProgressIndicator()
        else if (index == null)
          Text(strings.groupAccountUnknown)
        else
          _reviewRow(context, index),
        Wrap(
          children: [
            if (total > 1) ...[
              IconButton(
                tooltip: material.previousPageTooltip,
                icon: const Icon(Icons.chevron_left),
                onPressed: _loading || page == 0 ? null : () => _open(page - 1),
              ),
              IconButton(
                tooltip: material.nextPageTooltip,
                icon: const Icon(Icons.chevron_right),
                onPressed: _loading || page + 1 == total
                    ? null
                    : () => _open(page + 1),
              ),
            ],
            IconButton(
              tooltip: material.closeButtonTooltip,
              icon: const Icon(Icons.close),
              onPressed: _loading ? null : () => setState(() => _page = null),
            ),
          ],
        ),
      ],
    );
  }

  Widget _reviewRow(BuildContext context, int index) {
    final account = widget.status.group.memberAccounts[index];
    final name = widget.names[account.accountId];
    return _accountRow(
      context,
      index,
      account,
      name: name,
      subtitle: [
        if (name != null) l10nOf(context).groupAccountIndex(index + 1),
        _roleLabel(context, account.role),
      ].join(' · '),
      palette: widget.palette,
    );
  }
}

import 'package:flutter/material.dart';

import '../matrix_service.dart';
import 'matrix_verification_dialog.dart';
import 'route_visibility.dart';

/// Uses the room details route so retiring the room also retires a selected
/// member and any verification that started from their detail view.
class MatrixRoomMembersDialog extends StatefulWidget {
  const MatrixRoomMembersDialog({
    super.key,
    required this.roster,
    required this.current,
    required this.back,
  });

  final MatrixRoster roster;
  final bool Function() current;
  final VoidCallback back;

  @override
  State<MatrixRoomMembersDialog> createState() =>
      _MatrixRoomMembersDialogState();
}

class _MatrixRoomMembersDialogState extends State<MatrixRoomMembersDialog> {
  final _query = TextEditingController();
  String _filter = '';
  final _starts = <String?>[null];
  MatrixRosterMember? _selected;
  MatrixRosterChat? _chat;
  ({bool verified, bool crossSigning})? _identity;
  bool _busy = false;
  bool _failed = false;
  bool _inviting = false;
  bool _openFailed = false;
  String? _flow;

  MatrixRoster get _roster => widget.roster;
  bool get _current => mounted && widget.current() && _roster.current;
  bool get _visible =>
      _current &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  @override
  void initState() {
    super.initState();
    _load(initial: true);
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _load({bool initial = false, int step = 0}) async {
    if (_busy || _inviting || _selected != null || !initial && !_visible) {
      return;
    }
    if (step > 0) {
      final next = _roster.next;
      if (next == null) return;
      _starts.add(next);
    } else if (step < 0) {
      if (_starts.length <= 1) return;
      _starts.removeLast();
    } else {
      _filter = _query.text.trim();
      _starts.length = 1;
    }
    _busy = true;
    _failed = false;
    if (!initial) setState(() {});
    try {
      await _roster.read(query: _filter, after: _starts.last);
    } catch (_) {
      _failed = true;
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _check(
    MatrixRosterMember member, {
    MatrixRosterChat? verify,
  }) async {
    if (!_visible || _busy || !identical(member, _selected) || _flow != null) {
      return;
    }
    setState(() {
      _failed = false;
      _busy = true;
    });
    try {
      if (verify == null) {
        final state = await _roster.checkIdentity(member);
        if (!_current || !identical(member, _selected)) return;
        _identity = state;
        _chat = _roster.privateChat(member);
      } else {
        if (verify != _chat ||
            _identity?.crossSigning != true ||
            _identity?.verified != false) {
          return;
        }
        final flow = await _roster.verify(member, verify);
        if (!_current || !identical(member, _selected)) return;
        _flow = flow;
      }
    } catch (_) {
      _failed = true;
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _open(MatrixRosterMember member, MatrixRosterChat chat) async {
    if (!_visible ||
        _busy ||
        !identical(member, _selected) ||
        _flow != null ||
        _chat != chat ||
        !_roster.canOpen(member, chat)) {
      return;
    }
    setState(() {
      _busy = true;
      _openFailed = false;
    });
    try {
      final destination = await _roster.openDirect(member, chat);
      if (mounted &&
          _visible &&
          identical(member, _selected) &&
          destination.current(_roster.client)) {
        Navigator.of(context).pop(destination);
      }
    } catch (_) {
      _openFailed = true;
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Widget _person(MatrixRosterMember member) {
    final chat = _chat;
    final flow = _flow;
    final id = member.userId;
    if (flow != null && chat != null) {
      return MatrixVerificationDialog(
        client: _roster.client,
        expectedSession: _roster.client.sessionIncarnation,
        ownerCurrent: () => _current && _roster.chatCurrent(member, chat),
        userId: id,
        flowId: flow,
        otherName: id,
        weStarted: true,
      );
    }
    return AlertDialog(
      scrollable: true,
      title: Text(
        member.name ?? 'Matrix member',
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
      ),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(id, textDirection: TextDirection.ltr),
          if (id == _roster.owner) const Text('You'),
          if (member.creator)
            const Text('Room creator')
          else if (member.power case final level?)
            Text('Power level · $level'),
          if (id != _roster.owner) ...[
            const Divider(height: 32),
            if (chat != null && _roster.canOpen(member, chat))
              OutlinedButton.icon(
                key: const ValueKey('matrix-member-chat'),
                icon: const Icon(Icons.chat_outlined),
                onPressed: _busy ? null : () => _open(member, chat),
                label: const Text('Open encrypted chat'),
              ),
            if (_openFailed)
              const Text(
                'Could not confirm your private chat with this member.',
              ),
            if (_identity case final state?) ...[
              Text(
                state.verified
                    ? 'Verified identity'
                    : state.crossSigning
                    ? 'Identity not verified'
                    : 'Cross-signing unavailable',
              ),
              if (!state.verified && state.crossSigning)
                if (chat != null && _roster.chatCurrent(member, chat)) ...[
                  const Text(
                    'Send a verification request in this encrypted direct chat',
                  ),
                  Text(chat.id, textDirection: TextDirection.ltr),
                  FilledButton(
                    key: const ValueKey('matrix-member-verify'),
                    onPressed: _busy
                        ? null
                        : () => _check(member, verify: chat),
                    child: const Text('Request verification'),
                  ),
                ] else
                  const Text(
                    'Open an encrypted direct chat with this person to verify them.',
                  ),
            ],
            TextButton(
              key: const ValueKey('matrix-member-check'),
              onPressed: _busy ? null : () => _check(member),
              child: const Text('Check identity with Matrix'),
            ),
            if (_busy) const LinearProgressIndicator(),
            if (_failed)
              const Text(
                'Could not confirm identity. Check your connection or reopen the chat.',
              ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy
              ? null
              : () {
                  if (!_visible || !identical(_selected, member)) return;
                  setState(() {
                    _selected = null;
                    _chat = null;
                    _openFailed = false;
                    _identity = null;
                    _failed = false;
                  });
                },
          child: const Text('Back to members'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_current) return const SizedBox.shrink();
    if (_selected case final member?) return _person(member);
    if (_inviting) {
      return _InviteMember(
        roster: _roster,
        current: () => _visible && _inviting,
        back: () {
          if (_visible && _inviting) setState(() => _inviting = false);
        },
      );
    }
    final rows = _roster.members;
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 640),
        child: ListView.builder(
          key: ValueKey((_filter, _starts.last)),
          padding: const EdgeInsets.all(16),
          itemCount: rows.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      BackButton(onPressed: widget.back),
                      Expanded(
                        child: Text(
                          'Members',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                      ),
                      if (_roster.canInvite)
                        IconButton(
                          key: const ValueKey('matrix-member-invite'),
                          tooltip: 'Invite someone',
                          onPressed: _busy
                              ? null
                              : () {
                                  if (!_visible ||
                                      _busy ||
                                      _selected != null ||
                                      !_roster.canInvite ||
                                      !identical(rows, _roster.members)) {
                                    return;
                                  }
                                  setState(() => _inviting = true);
                                },
                          icon: const Icon(Icons.person_add_outlined),
                        ),
                      IconButton(
                        tooltip: 'Refresh from local sync',
                        onPressed: _busy ? null : _load,
                        icon: const Icon(Icons.refresh),
                      ),
                    ],
                  ),
                  if (!_busy && !_failed)
                    Text(
                      _roster.partial
                          ? 'Partial list · ${_roster.known} synced'
                          : '${_roster.known} synced',
                    ),
                  TextField(
                    key: const ValueKey('matrix-member-search'),
                    controller: _query,
                    autocorrect: false,
                    enableSuggestions: false,
                    textDirection: TextDirection.ltr,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _load(),
                    decoration: InputDecoration(
                      hintText: 'Search synced Matrix IDs',
                      suffixIcon: IconButton(
                        tooltip: 'Search members',
                        onPressed: _busy ? null : _load,
                        icon: const Icon(Icons.search),
                      ),
                    ),
                  ),
                  if (_busy)
                    const LinearProgressIndicator()
                  else if (_failed)
                    const Text('Could not load this list. Reopen room details.')
                  else ...[
                    if (_starts.length > 1 || _roster.next != null)
                      Row(
                        children: [
                          IconButton(
                            tooltip: 'Previous page',
                            onPressed: _starts.length == 1
                                ? null
                                : () => _load(step: -1),
                            icon: const Icon(Icons.chevron_left),
                          ),
                          Expanded(
                            child: Text(
                              'Page ${_starts.length}',
                              textAlign: TextAlign.center,
                            ),
                          ),
                          IconButton(
                            tooltip: 'Next page',
                            onPressed: _roster.next == null
                                ? null
                                : () => _load(step: 1),
                            icon: const Icon(Icons.chevron_right),
                          ),
                        ],
                      ),
                    if (rows.isEmpty) const Text('No synced members match.'),
                  ],
                ],
              );
            }
            final row = rows[index - 1];
            return ListTile(
              key: ValueKey('matrix-member-${row.userId}'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                row.name ?? row.userId,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: row.name == null
                  ? null
                  : Text(row.userId, textDirection: TextDirection.ltr),
              trailing: row.userId == _roster.owner
                  ? const Text('You')
                  : const Icon(Icons.chevron_right),
              onTap: () {
                if (!_visible ||
                    _busy ||
                    _inviting ||
                    !identical(rows, _roster.members)) {
                  return;
                }
                setState(() {
                  _selected = row;
                  _chat = _roster.privateChat(row);
                });
              },
            );
          },
        ),
      ),
    );
  }
}

class _InviteMember extends StatefulWidget {
  const _InviteMember({
    required this.roster,
    required this.current,
    required this.back,
  });
  final MatrixRoster roster;
  final bool Function() current;
  final VoidCallback back;

  @override
  State<_InviteMember> createState() => _InviteMemberState();
}

class _InviteMemberState extends State<_InviteMember> {
  final _user = TextEditingController();
  bool _busy = false;
  bool _failed = false;
  bool _submitted = false;
  MatrixInvitation? _review;

  bool get _visible => mounted && widget.current() && widget.roster.current;

  @override
  void dispose() {
    _user.dispose();
    super.dispose();
  }

  Future<void> _act(MatrixInvitation? reviewed) async {
    if (!_visible ||
        _busy ||
        _submitted ||
        !identical(_review, reviewed) ||
        !widget.roster.canInvite) {
      return;
    }
    if (reviewed != null && !reviewed.current) return;
    final id = _user.text;
    setState(() {
      _busy = true;
      _submitted = reviewed != null;
      _failed = false;
    });
    try {
      if (reviewed == null) {
        final plan = await widget.roster.reviewInvite(id);
        if (_visible && _user.text == id) _review = plan;
      } else {
        await reviewed.send();
      }
    } catch (_) {
      _failed = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final roster = widget.roster;
    final review = _review;
    final changed =
        !_submitted && (!roster.canInvite || review?.current == false);
    return AlertDialog(
      scrollable: true,
      title: const Text('Invite to Matrix room'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(roster.client.room(roster.roomId)?.name ?? ''),
          Text(roster.roomId, textDirection: TextDirection.ltr),
          const SizedBox(height: 8),
          Text('Inviting as ${roster.owner}', textDirection: TextDirection.ltr),
          const SizedBox(height: 12),
          if (review == null)
            TextField(
              key: const ValueKey('matrix-invite-user'),
              enabled: !_busy && !changed,
              controller: _user,
              autocorrect: false,
              enableSuggestions: false,
              textDirection: TextDirection.ltr,
              decoration: const InputDecoration(
                labelText: 'Matrix ID',
                hintText: '@person:example.org',
              ),
              onSubmitted: (_) => _act(null),
            )
          else ...[
            Text(
              review.userId,
              textDirection: TextDirection.ltr,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (!_submitted && !changed) ...[
              const SizedBox(height: 12),
              const Text(
                'The invite reveals this room and your Matrix ID to this person.',
              ),
              Text(switch (review.history) {
                'joined' => 'Room history starts when they join.',
                'invited' => 'Room history starts with the invitation.',
                'shared' => 'They may see earlier messages after joining.',
                _ => 'This room allows public history.',
              }),
              Text(
                review.encrypted
                    ? 'Conest sends the invitation without sharing old encryption keys.'
                    : 'Messages in this room are unencrypted.',
              ),
            ],
          ],
          if (_busy)
            const LinearProgressIndicator()
          else if (changed)
            const Text('This room changed. Reopen members to review again.')
          else if (_submitted)
            Text(
              _failed
                  ? 'Delivery is uncertain. Check the room before inviting again.'
                  : 'Invitation sent. They will appear in the member list when they join.',
            )
          else if (_failed)
            const Text(
              'Check the Matrix ID and your permission to invite. They may already be a member or have an invitation.',
            ),
        ],
      ),
      actions: [
        TextButton(
          key: const ValueKey('matrix-invite-back'),
          onPressed: _busy
              ? null
              : () {
                  if (_visible && !_busy) widget.back();
                },
          child: const Text('Back to members'),
        ),
        if (!_submitted && !changed)
          FilledButton(
            key: ValueKey(
              review == null ? 'matrix-invite-review' : 'matrix-invite-confirm',
            ),
            onPressed: _busy ? null : () => _act(review),
            child: Text(
              review == null ? 'Review invitation' : 'Send invitation',
            ),
          ),
      ],
    );
  }
}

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
    if (_busy || _selected != null || !initial && !_visible) return;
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
                if (!_visible || _busy || !identical(rows, _roster.members)) {
                  return;
                }
                setState(() => _selected = row);
              },
            );
          },
        ),
      ),
    );
  }
}

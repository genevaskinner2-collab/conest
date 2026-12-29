import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../matrix_service.dart';
import 'matrix_recent_history.dart';
import 'matrix_room_members.dart';
import 'route_visibility.dart';

/// Only confirm a change for the same room membership and priority the
/// person reviewed. The server's next sync supplies the new list order.
class MatrixRoomDetails extends StatefulWidget {
  const MatrixRoomDetails({
    super.key,
    required this.client,
    required this.roomId,
    required this.membership,
    required this.current,
  });

  final MatrixClientService client;
  final String roomId;
  final Object membership;
  final bool Function() current;

  @override
  State<MatrixRoomDetails> createState() => _MatrixRoomDetailsState();
}

class _MatrixRoomDetailsState extends State<MatrixRoomDetails> {
  MatrixRoomPriority? _choice;
  bool _busy = false;
  bool _failed = false;
  bool _reviewFailed = false;
  MatrixLeaveReview? _leaving;
  MatrixRoster? _roster;
  bool _recent = false;
  late final _original = _room?.priority;

  MatrixRoom? get _room =>
      widget.current() &&
          identical(
            widget.membership,
            widget.client.roomIncarnation(widget.roomId),
          )
      ? widget.client.room(widget.roomId)
      : null;

  bool get _visible =>
      mounted &&
      !_busy &&
      _room != null &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  Future<void> _reviewLeave() async {
    if (!_visible || _room?.invited != false || _leaving != null) return;
    setState(() {
      _busy = true;
      _reviewFailed = false;
    });
    try {
      final result = await widget.client.reviewLeave(
        widget.roomId,
        widget.membership,
      );
      if (mounted && _room != null && allContainingRoutesCurrent(context)) {
        _leaving = result;
      }
    } catch (_) {
      if (mounted) _reviewFailed = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _leaveReview(MatrixRoom room, MatrixLeaveReview plan) => AlertDialog(
    title: const Text('Leave this Matrix room?'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(room.name, style: Theme.of(context).textTheme.titleMedium),
        SelectableText(plan.roomId, textDirection: TextDirection.ltr),
        const SizedBox(height: 12),
        Text('Leaving as ${plan.owner}', textDirection: TextDirection.ltr),
        if (plan.lastMember)
          const Text(
            'You appear to be the last member. You may lose access permanently.',
          )
        else if (!plan.public)
          const Text('You may need another invitation to rejoin.'),
        const SizedBox(height: 12),
        const Text(
          'Your draft will no longer be available. Existing messages remain with other members.',
        ),
      ],
    ),
    actions: [
      TextButton(
        key: const ValueKey('matrix-leave-cancel'),
        onPressed: () {
          if (_visible && identical(_leaving, plan)) {
            setState(() => _leaving = null);
          }
        },
        child: Text(l10nOf(context).actionCancel),
      ),
      FilledButton(
        key: const ValueKey('matrix-leave-confirm'),
        style: FilledButton.styleFrom(
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
        onPressed: () {
          if (!_visible || !identical(_leaving, plan)) return;
          _leaving = null;
          Navigator.of(context).pop(plan);
        },
        child: const Text('Leave room'),
      ),
    ],
  );

  Future<void> _save(
    MatrixRoomPriority expected,
    MatrixRoomPriority next,
  ) async {
    if (!_visible ||
        _room?.priority != expected ||
        _choice != next ||
        next == expected) {
      return;
    }
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await widget.client.setRoomPriority(
        widget.roomId,
        widget.membership,
        expected,
        next,
      );
      if (!mounted || _room == null || !allContainingRoutesCurrent(context)) {
        return;
      }
      Navigator.of(context).pop(true);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.client,
    builder: (context, _) {
      final room = _room;
      final labels = l10nOf(context);
      if (room == null) return const SizedBox.shrink();
      if (_leaving case final plan?) return _leaveReview(room, plan);
      if (_recent) {
        return MatrixRecentHistoryDialog(
          client: widget.client,
          roomId: room.roomId,
          membership: widget.membership,
          current: widget.current,
          back: () {
            if (_visible && _recent) setState(() => _recent = false);
          },
        );
      }
      if (_roster case final roster?) {
        return MatrixRoomMembersDialog(
          key: ObjectKey(roster),
          roster: roster,
          current: widget.current,
          back: () {
            if (_visible && identical(_roster, roster)) {
              setState(() => _roster = null);
            }
          },
        );
      }
      final expected = _original;
      final changed = room.priority != expected;
      final choice = _choice ?? expected;
      return AlertDialog(
        title: Text(room.name, maxLines: 3, overflow: TextOverflow.ellipsis),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (room.alias case final alias?) SelectableText(alias),
            SelectableText(room.roomId),
            if (widget.client.supportsRoomMembers && !room.invited)
              TextButton.icon(
                key: const ValueKey('matrix-members'),
                icon: const Icon(Icons.people_outline),
                label: Text(
                  room.members > 0 ? 'Members · ${room.members}' : 'Members',
                ),
                onPressed: _busy
                    ? null
                    : () {
                        if (!_visible ||
                            _room?.invited != false ||
                            _leaving != null ||
                            _roster != null ||
                            _recent ||
                            !widget.client.supportsRoomMembers) {
                          return;
                        }
                        setState(
                          () => _roster = widget.client.openRoster(
                            widget.roomId,
                            widget.membership,
                          ),
                        );
                      },
              )
            else if (room.members > 0)
              Text('Members · ${room.members}'),
            if (widget.client.supportsRecentHistory && !room.invited)
              TextButton.icon(
                key: const ValueKey('matrix-recent-history'),
                icon: const Icon(Icons.history),
                label: const Text('Recent messages on this device'),
                onPressed: _busy
                    ? null
                    : () {
                        if (!_visible ||
                            _room?.invited != false ||
                            _leaving != null ||
                            _roster != null ||
                            !widget.client.supportsRecentHistory) {
                          return;
                        }
                        setState(() => _recent = true);
                      },
              ),
            if (room.public == true) const Text('Anyone can join'),
            if (room.public == false) const Text('Joining is restricted'),
            Text(
              room.encrypted
                  ? labels.uiEndToEndEncryptedMatrix9E4418
                  : labels.uiThisChatIsNotEncrypted799D99,
            ),
            if (!room.invited && expected != null) ...[
              const Divider(height: 32),
              Text(
                'Room priority',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const Text('Sync this preference with your Matrix account.'),
              if (changed && !_busy)
                const Text('Priority changed. Reopen this panel to review it.')
              else
                Wrap(
                  spacing: 8,
                  children: [
                    for (final priority in MatrixRoomPriority.values)
                      ChoiceChip(
                        key: ValueKey('matrix-priority-${priority.name}'),
                        selected: choice == priority,
                        label: Text(switch (priority) {
                          MatrixRoomPriority.favorite => 'Favorite',
                          MatrixRoomPriority.normal => 'Normal',
                          MatrixRoomPriority.low => 'Low priority',
                        }),
                        onSelected: _busy
                            ? null
                            : (selected) {
                                if (!_visible || !selected) return;
                                setState(() {
                                  _choice = priority;
                                  _failed = false;
                                });
                              },
                      ),
                  ],
                ),
              if (_failed)
                Text(
                  'Could not save room priority. Check your connection.',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
            if (widget.client.canLeaveRoom && !room.invited) ...[
              const Divider(height: 28),
              TextButton.icon(
                key: const ValueKey('matrix-leave-review'),
                onPressed: _busy ? null : _reviewLeave,
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                icon: const Icon(Icons.logout),
                label: const Text('Leave room…'),
              ),
              if (_reviewFailed)
                const Text('Could not confirm your room membership.'),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              if (allContainingRoutesCurrent(context)) {
                Navigator.of(context).pop();
              }
            },
            child: Text(labels.actionClose),
          ),
          if (!room.invited && !changed && expected != null && choice != null)
            FilledButton(
              key: const ValueKey('matrix-priority-save'),
              onPressed: _busy || choice == expected
                  ? null
                  : () => _save(expected, choice),
              child: Text(labels.actionSave),
            ),
        ],
      );
    },
  );
}

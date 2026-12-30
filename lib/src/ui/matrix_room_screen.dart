import '../app_locales.dart';
import 'forwarding.dart';
import 'file_metadata_consent.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import '../conest_theme.dart';
import '../matrix_history_search.dart';
import '../matrix_media.dart';
import '../matrix_service.dart';
import '../matrix_timeline.dart';
import '../network_errors.dart';
import '../chat/matrix_message_actions.dart';
import '../chat/message_action.dart';
import 'external_photo.dart';
import 'external_video_screen.dart';
import 'matrix_history_screen.dart';
import 'matrix_room_details.dart';
import 'matrix_typing_status.dart';
import 'matrix_verification_dialog.dart';
import '../platform_bridge.dart';
import 'link_cleaning.dart';
import 'courier_chat.dart';
import 'linked_text.dart';
import 'route_visibility.dart';

part 'matrix_thread_screen.dart';

String _mediaFailure(BuildContext context, Object error) {
  final labels = l10nOf(context);
  final limit = RegExp(
    r'M_CONEST_UPLOAD_LIMIT ([0-9]{1,16})\b',
  ).firstMatch('$error')?.group(1);
  if (limit != null) {
    final mb = int.parse(limit) / 1000000;
    return labels.uiFileIsLargerThanTheAF488F(mb.toString());
  }
  return isTransientNetworkError(error)
      ? labels.uiServerNotReached62FED2
      : labels.uiUnavailable2C9C1F;
}

/// Shared by the standalone client and combined chat list. Bind both the
/// dialog and the result to the original login and the joined membership.
Future<void> startMatrixChat(
  BuildContext context,
  MatrixClientService client,
  ConestPalette palette,
) async {
  final session = client.sessionIncarnation;
  if (session == null) return;
  bool current() =>
      context.mounted && identical(client.sessionIncarnation, session);
  final route = DialogRoute<(String, Object)>(
    context: context,
    builder: (_) => _MatrixStartDialog(client: client, current: current),
  );
  void retire() {
    if (current()) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route.isActive) route.navigator?.removeRoute(route);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  client.addListener(retire);
  final (String, Object)? opened;
  try {
    opened = await Navigator.of(context, rootNavigator: true).push(route);
  } finally {
    client.removeListener(retire);
  }
  if (opened == null ||
      !context.mounted ||
      !current() ||
      !allContainingRoutesCurrent(context) ||
      !identical(client.roomIncarnation(opened.$1), opened.$2)) {
    return;
  }
  final roomId = opened.$1;
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) =>
          MatrixRoomScreen(client: client, roomId: roomId, palette: palette),
    ),
  );
}

class _MatrixStartDialog extends StatefulWidget {
  const _MatrixStartDialog({required this.client, required this.current});
  final MatrixClientService client;
  final bool Function() current;

  @override
  State<_MatrixStartDialog> createState() => _MatrixStartDialogState();
}

enum _StartMode { direct, join, group }

class _MatrixStartDialogState extends State<_MatrixStartDialog> {
  final _input = TextEditingController();
  final _invitees = TextEditingController();
  _StartMode _mode = _StartMode.direct;
  MatrixRoomPlan? _review;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    _invitees.dispose();
    super.dispose();
  }

  bool get _active =>
      mounted &&
      widget.current() &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  Future<void> _submit(_StartMode mode, MatrixRoomPlan? review) async {
    if (!_active || _busy || mode != _mode || !identical(review, _review)) {
      return;
    }
    final target = _input.text.trim();
    if (target.isEmpty) return;
    final client = widget.client;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (mode == _StartMode.group && review == null) {
        final plan = await client.reviewPrivateRoom(target, _invitees.text);
        if (_active) _review = plan;
        return;
      }
      final roomId = switch (mode) {
        _StartMode.direct => await client.createDirectMessage(target),
        _StartMode.join => await client.joinRoomAddress(target),
        _StartMode.group => await client.createPrivateRoom(review!),
      };
      if (!mounted || !_active) return;
      final membership = client.roomIncarnation(roomId);
      if (membership == null || client.room(roomId)?.invited != false) {
        _error = 'The room is not available yet. Check your room list.';
        return;
      }
      Navigator.of(context).pop((roomId, membership));
    } catch (error) {
      if (!mounted || !_active) return;
      _error = switch (mode) {
        _StartMode.direct => l10nOf(
          context,
        ).uiCouldNotStartTheChatAE2F54(_mediaFailure(context, error)),
        _StartMode.join =>
          'Could not join. Check the room address and your access.',
        _StartMode.group when review == null =>
          'Check the room name and Matrix IDs. Leave out your own ID and duplicates.',
        _StartMode.group =>
          'Could not confirm room creation. Check your room list before trying again.',
      };
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          if (review != null) _review = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    final mode = _mode;
    final plan = _review;
    return AlertDialog(
      scrollable: true,
      title: Text(
        plan != null ? 'Review private room' : labels.uiNewMatrixChatC065C8,
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (plan != null) ...[
            Text(plan.name, style: Theme.of(context).textTheme.titleMedium),
            Text('Creating as ${plan.owner}'),
            const Divider(height: 24),
            if (plan.invitees.isEmpty)
              const Text('No invitations will be sent.')
            else ...[
              Text(
                plan.invitees.length == 1
                    ? 'Send one invitation'
                    : 'Send invitations to ${plan.invitees.length} people',
              ),
              SelectableText(
                plan.invitees.join('\n'),
                textDirection: TextDirection.ltr,
              ),
            ],
          ] else ...[
            Wrap(
              spacing: 8,
              children: [
                for (final option in _StartMode.values)
                  if (option != _StartMode.group ||
                      widget.client.canCreatePrivateRoom)
                    ChoiceChip(
                      key: ValueKey(switch (option) {
                        _StartMode.direct => 'matrix-direct',
                        _StartMode.join => 'matrix-join-room',
                        _StartMode.group => 'matrix-create-room',
                      }),
                      label: Text(switch (option) {
                        _StartMode.direct => 'Direct chat',
                        _StartMode.join => 'Join room',
                        _StartMode.group => 'New room',
                      }),
                      selected: option == mode,
                      onSelected: _busy
                          ? null
                          : (selected) {
                              if (!_active || !selected || _busy) return;
                              setState(() {
                                _input.clear();
                                _invitees.clear();
                                _mode = option;
                                _error = null;
                              });
                            },
                    ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('matrix-start-target'),
              controller: _input,
              enabled: !_busy,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: switch (mode) {
                  _StartMode.direct => labels.uiMatrixUser70A560,
                  _StartMode.join => 'Room alias or ID',
                  _StartMode.group => 'Private room name',
                },
                hintText: switch (mode) {
                  _StartMode.direct => labels.uiNameMatrixOrgD0BB06,
                  _StartMode.join => '#room:example.org',
                  _StartMode.group => null,
                },
              ),
              onSubmitted: mode == _StartMode.direct
                  ? (_) => _submit(mode, null)
                  : null,
            ),
            if (mode == _StartMode.group)
              TextField(
                key: const ValueKey('matrix-start-invitees'),
                controller: _invitees,
                enabled: !_busy,
                minLines: 2,
                maxLines: 5,
                autocorrect: false,
                enableSuggestions: false,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(
                  labelText: 'Invite people (optional)',
                  hintText: '@friend:example.org',
                  helperText: 'One Matrix ID per line',
                ),
              ),
          ],
          if (mode != _StartMode.direct)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                mode == _StartMode.group
                    ? 'Invite-only room with encrypted messages. The room name and membership are visible to participating servers.'
                    : 'Room members can see your Matrix ID and profile. Rooms may be public and unencrypted.',
              ),
            ),
          if (_busy)
            Text(switch (mode) {
              _StartMode.join => 'Joining room…',
              _StartMode.direct => 'Opening chat…',
              _StartMode.group =>
                plan == null ? 'Reviewing…' : 'Creating room…',
            }),
          if (_error case final error?)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            if (!_active) return;
            if (!_busy && plan != null && identical(_review, plan)) {
              setState(() => _review = null);
            } else {
              Navigator.of(context).pop();
            }
          },
          child: Text(
            _busy
                ? labels.actionClose
                : plan != null
                ? labels.menuEdit
                : labels.actionCancel,
          ),
        ),
        FilledButton(
          key: const ValueKey('matrix-start-submit'),
          onPressed: _busy ? null : () => _submit(mode, plan),
          child: Text(switch (mode) {
            _StartMode.join => labels.uiJoinE0D731,
            _StartMode.direct => labels.uiStartChat18BB58,
            _StartMode.group when plan == null => 'Review',
            _StartMode.group =>
              plan!.invitees.isEmpty ? 'Create room' : 'Create and invite',
          }),
        ),
      ],
    );
  }
}

/// One Matrix room or DM: timeline with history paging, media, replies,
/// edits, reactions and deletes, and a composer with attachments.
class MatrixRoomScreen extends StatefulWidget {
  const MatrixRoomScreen({
    super.key,
    required this.client,
    required this.roomId,
    required this.palette,
    this.pickAttachment = FilePicker.pickFiles,
    this.directDestination,
    this.initialMessage,
  });

  final MatrixClientService client;
  final String roomId;
  final Future<FilePickerResult?> Function() pickAttachment;
  final MatrixRosterDestination? directDestination;
  final MatrixHistoryMatch? initialMessage;
  final ConestPalette palette;

  @override
  State<MatrixRoomScreen> createState() => _MatrixRoomScreenState();
}

typedef _RoomDisplay = ({
  MatrixTimeline timeline,
  int revision,
  bool older,
  bool membershipEvents,
  String? owner,
  String? name,
  String? partner,
  bool? encrypted,
  bool? invited,
});

class _MatrixRoomScreenState extends State<MatrixRoomScreen>
    with WidgetsBindingObserver {
  final _composer = TextEditingController();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _viewportKey = GlobalKey();
  BuildContext? _newestContext;
  _RoomDisplay? _rendered;
  MatrixTimelineRows? _rows;
  String? _readThrough;
  MatrixHistoryMatch? _historyAnchor;
  MatrixHistoryMatch? _replyOrigin;
  MatrixTimelineItem? _renderedNewest;
  int? _renderedRevision;
  bool _holdingLatest = false;
  bool _readScheduled = false;
  MatrixTimelineItem? _replyTo;
  MatrixThreadReply? _thread;
  MatrixTimelineItem? _editing;
  int? _editingRevision;
  int? _replyRevision;
  Object? _targetRoom;
  MatrixTimeline? _loadingTimeline;
  MatrixTimeline? _emptyPageTimeline;
  bool _handlingInvite = false;
  bool _acceptingInvite = false;
  bool _sending = false;
  bool _pickingAttachment = false;
  // Live messages move rows between list indices. Keep each save with the
  // event for as long as it remains loaded, without retaining its media.
  Expando<_MatrixDownload> _downloads = Expando();
  String? _sendFailure;
  MatrixTextAttempt? _retry;
  MatrixRoomDraft? _draft;
  MatrixTypingSession? _typing;
  bool _draftProblem = false;
  String? _beforeEdit;
  String? _deferredDraft;
  Object _composerIntent = Object();
  Route<Object>? _roomDialog;
  MatrixCaptionEdit? _captionEdit;
  bool _leaving = false;
  String? _lastRead;
  late MatrixClientService _boundClient;
  Object? _boundSession;
  Object? _boundRoom;
  Object _viewGeneration = Object();
  bool _retired = false;

  MatrixClientService get _client => widget.client;
  bool get _currentSession =>
      !_retired &&
      identical(_client, _boundClient) &&
      _boundSession != null &&
      identical(_client.sessionIncarnation, _boundSession);
  bool get _directCurrent {
    final destination = widget.directDestination;
    return destination == null ||
        destination.roomId == widget.roomId && destination.current(_client);
  }

  bool get _currentView =>
      _currentSession &&
      _directCurrent &&
      _boundRoom != null &&
      identical(_client.roomIncarnation(widget.roomId), _boundRoom);

  bool _canAct(Object generation) =>
      mounted &&
      !_leaving &&
      identical(generation, _viewGeneration) &&
      _currentView &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled;

  void _clearOldScope() {
    _viewGeneration = Object();
    _leaving = false;
    _closeRoomDialog();
    _typing?.close();
    _typing = null;
    _draft?.close();
    _draft = null;
    _draftProblem = false;
    _beforeEdit = null;
    _deferredDraft = null;
    _composerIntent = Object();
    _retry = null;
    _composer.clear();
    _replyTo = null;
    _thread = null;
    _editing = null;
    _editingRevision = null;
    _replyRevision = null;
    _targetRoom = null;
    _lastRead = null;
    _rows = null;
    _rendered = null;
    _newestContext = null;
    _readThrough = null;
    _historyAnchor = null;
    _replyOrigin = null;
    _renderedNewest = null;
    _renderedRevision = null;
    _holdingLatest = false;
    _partnerState = null;
    _partnerStateFor = null;
    _partnerStateRoom = null;
    _loadingTimeline = null;
    _emptyPageTimeline = null;
    _handlingInvite = false;
    _acceptingInvite = false;
    _sending = false;
    _pickingAttachment = false;
    _downloads = Expando();
    _sendFailure = null;
  }

  /// The other person of a direct chat, and whether they are verified.
  String? get _partner {
    final partner = _client.room(widget.roomId)?.directPartner;
    return partner == _client.userId ? null : partner;
  }

  ({bool verified, bool crossSigning})? _partnerState;
  String? _partnerStateFor;
  Object? _partnerStateRoom;

  Future<void> _checkPartner() async {
    if (!_currentView) return;
    final generation = _viewGeneration;
    final client = _client;
    final room = client.roomIncarnation(widget.roomId);
    final partner = _partner;
    if (partner == null) return;
    _partnerState = null;
    _partnerStateFor = partner;
    _partnerStateRoom = room;
    try {
      final state = await client.userVerification(partner);
      if (mounted &&
          _currentView &&
          identical(generation, _viewGeneration) &&
          room != null &&
          identical(room, client.roomIncarnation(widget.roomId)) &&
          _partner == partner) {
        setState(() => _partnerState = state);
      }
    } catch (_) {
      // Unknown for now; the action stays available.
    }
  }

  Future<void> _verifyPartner(Object generation, String partner) async {
    if (!_canAct(generation) || _partner != partner) return;
    final client = _client;
    final room = client.roomIncarnation(widget.roomId);
    final session = client.sessionIncarnation;
    if (room == null || session == null) return;
    bool samePartner() =>
        _canAct(generation) &&
        identical(room, client.roomIncarnation(widget.roomId)) &&
        _partner == partner;
    try {
      final flowId = await client.verifyUser(partner, roomId: widget.roomId);
      if (!mounted || !samePartner()) return;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => MatrixVerificationDialog(
          client: client,
          expectedSession: session,
          ownerCurrent: () =>
              mounted &&
              identical(generation, _viewGeneration) &&
              _currentView &&
              identical(room, client.roomIncarnation(widget.roomId)) &&
              _partner == partner,
          userId: partner,
          flowId: flowId,
          weStarted: true,
          otherName: client.room(widget.roomId)?.name ?? partner,
        ),
      );
    } catch (error) {
      if (mounted && samePartner()) _show('Could not verify: $error');
    }
    if (mounted && samePartner()) await _checkPartner();
  }

  Future<void> _openDraft() async {
    if (!_currentView) return;
    final generation = _viewGeneration;
    bool current() =>
        mounted && identical(generation, _viewGeneration) && _currentView;
    final editor = _draft = _client.openDraft(widget.roomId, (failed) {
      if (current()) setState(() => _draftProblem = failed);
    });
    if (editor == null) return;
    final text = await editor.initial;
    if (!current() || text == null || text.isEmpty) return;
    // A reply or edit can start before disk returns the plain draft. Keep
    // that draft separate from the targeted text until the target closes.
    if (_editing != null || _replyTo != null) {
      _deferredDraft = text;
    } else if (_composer.text.isEmpty) {
      _restoreDraft(text);
    }
  }

  void _restoreDraft(String text) {
    _composer.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  @override
  void initState() {
    super.initState();
    _boundClient = widget.client;
    _boundSession = widget.client.sessionIncarnation;
    _boundRoom = widget.client.roomIncarnation(widget.roomId);
    _retired = !_directCurrent;
    _client.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
    _scroll.addListener(_scheduleRead);
    _composer.addListener(() {
      if (_retry != null && _composer.text.trim() != _retry!.body) {
        _retry = null;
      }
      // Replies and edits require their live target. Never restore their
      // contents as an unrelated plain message.
      if (_editing == null && _replyTo == null) _draft?.replace(_composer.text);
    });
    unawaited(_openDraft());
    unawaited(_checkPartner());
    if (_currentView && _client.timeline(widget.roomId).isEmpty) {
      unawaited(_loadOlder());
    }
  }

  @override
  void didUpdateWidget(covariant MatrixRoomScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.client, widget.client) ||
        oldWidget.roomId != widget.roomId ||
        !identical(oldWidget.initialMessage, widget.initialMessage) ||
        !identical(oldWidget.directDestination, widget.directDestination)) {
      oldWidget.client.removeListener(_changed);
      _clearOldScope();
      _boundClient = widget.client;
      _boundSession = widget.client.sessionIncarnation;
      _boundRoom = widget.client.roomIncarnation(widget.roomId);
      _retired = !_directCurrent;
      _boundClient.addListener(_changed);
      unawaited(_openDraft());
      unawaited(_checkPartner());
      if (_currentView && _client.timeline(widget.roomId).isEmpty) {
        unawaited(_loadOlder());
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scroll.removeListener(_scheduleRead);
    _boundClient.removeListener(_changed);
    _closeRoomDialog();
    _typing?.close();
    _draft?.close();
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // The client is shared by every room. An unrelated sync or a refreshed
  // summary with the same header must not rebuild each visible bubble.
  _RoomDisplay _display(MatrixTimeline timeline, MatrixRoom? room) => (
    timeline: timeline,
    revision: timeline.displayRevision,
    older: _client.hasOlder(widget.roomId),
    membershipEvents: _client.showMembershipEvents,
    owner: _client.userId,
    name: room?.name,
    partner: _partner,
    encrypted: room?.encrypted,
    invited: room?.invited,
  );

  void _changed() {
    if (!mounted || _retired) return;
    // Joining from this invitation starts a new membership. A missing room
    // or a session change still permanently retires the old route.
    if (_acceptingInvite &&
        _currentSession &&
        _client.room(widget.roomId)?.invited == false) {
      _clearOldScope();
      _boundRoom = _client.roomIncarnation(widget.roomId);
      unawaited(_openDraft());
    }
    if (!_currentView) {
      _retired = true;
      _clearOldScope();
      setState(() {});
      return;
    }
    if (_captionEdit?.current == false ||
        (_sending && _roomDialog is DialogRoute<bool> && !_canAttach)) {
      _closeRoomDialog();
    }
    final partner = _partner;
    if (_partnerStateFor != partner ||
        !identical(_partnerStateRoom, _client.roomIncarnation(widget.roomId))) {
      _partnerState = null;
      _partnerStateFor = partner;
      _partnerStateRoom = _client.roomIncarnation(widget.roomId);
      if (partner != null) unawaited(_checkPartner());
    }
    // Gaps, recovery and verification can replace a timeline while its
    // old page is still pending. The new cursor must be usable immediately.
    final timeline = _client.timeline(widget.roomId);
    if (_display(timeline, _client.room(widget.roomId)) != _rendered) {
      setState(() {});
    }
    if (!identical(_loadingTimeline, timeline)) _loadingTimeline = null;
    if (!identical(_emptyPageTimeline, timeline)) _emptyPageTimeline = null;
    if (timeline.isEmpty &&
        _emptyPageTimeline == null &&
        _client.hasOlder(widget.roomId) &&
        _loadingTimeline == null) {
      unawaited(_loadOlder());
    }
    // A failed receipt can retry on a subsequent sync, even if the room
    // has not changed. A rebuilt room checks visibility after layout.
    if (_lastRead != _renderedNewest?.eventId &&
        _readThrough == null &&
        _historyAnchor == null) {
      _scheduleRead();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!allContainingRoutesCurrent(context) ||
        !TickerMode.valuesOf(context).enabled) {
      _typing?.stop();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleRead();
    } else {
      _typing?.stop();
      unawaited(_draft?.flush());
    }
  }

  void _scheduleRead() {
    if (!mounted || _readScheduled) return;
    _readScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readScheduled = false;
      if (!mounted) return;
      if (_holdingLatest) {
        // Expose pending rows only once the old end is actually reached.
        // The new layout checks its own newest event before any receipt.
        if (_scroll.hasClients && _scroll.position.extentBefore == 0) {
          setState(() {});
        }
        return;
      }
      _markRead();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool _newestFullyVisible() {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    final row = _newestContext;
    if (row == null || !row.mounted) return false;
    final newest = row.findRenderObject();
    if (viewport is! RenderBox ||
        newest is! RenderBox ||
        !viewport.hasSize ||
        !newest.hasSize ||
        viewport.size.isEmpty ||
        newest.size.isEmpty) {
      return false;
    }
    final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
    final newestRect = newest.localToGlobal(Offset.zero) & newest.size;
    return viewportRect.contains(newestRect.topLeft) &&
        viewportRect.contains(
          newestRect.bottomRight - const Offset(0.01, 0.01),
        );
  }

  // Keep the reverse list's endpoint fixed while the reader is scrolled
  // away. Edits and earlier pages stay live. No new bubble heights need
  // to be estimated or measured to compensate for an incoming batch.
  int _displayCount(MatrixTimeline timeline, MatrixTimelineRows rows) {
    final end = _renderedNewest;
    if (end == null ||
        _historyAnchor != null ||
        _readThrough != null ||
        rows.length == 0 ||
        identical(rows[rows.length - 1], end) ||
        !identical(timeline[end.eventId], end) ||
        !_scroll.hasClients ||
        !_scroll.position.hasContentDimensions ||
        _scroll.position.extentBefore == 0) {
      return rows.length;
    }
    final row = rows.rowForPosition(timeline.positionOf(end.eventId)!);
    return row == null ? rows.length : row + 1;
  }

  void _markRead() {
    // A native chooser can cover the room without changing the Flutter
    // route or app lifecycle. Recheck after it closes, even on cancellation.
    if (_pickingAttachment ||
        !_currentView ||
        _roomDialog is MaterialPageRoute<MatrixHistorySelection> ||
        _readThrough != null ||
        _historyAnchor != null) {
      return;
    }
    final generation = _viewGeneration;
    final timeline = _client.timeline(widget.roomId);
    final room = _client.room(widget.roomId);
    if (timeline.isEmpty || room == null || room.invited) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if ((lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
        !allContainingRoutesCurrent(context) ||
        !TickerMode.valuesOf(context).enabled ||
        !_scroll.hasClients ||
        _scroll.position.extentBefore > 0 ||
        _scroll.position.viewportDimension <= 0 ||
        !_newestFullyVisible()) {
      return;
    }
    final rendered = _renderedNewest;
    if (rendered == null ||
        !identical(rendered, timeline.lastVisible(showMembership: true)) ||
        rendered.contentRevision != _renderedRevision) {
      return;
    }
    final last = rendered.eventId;
    if (last == _lastRead) return;
    _lastRead = last;
    unawaited(
      _client.markRead(widget.roomId, last).catchError((Object _) {
        // Tried again on the next change (sync brings one soon).
        if (identical(generation, _viewGeneration) && _lastRead == last) {
          _lastRead = null;
        }
      }),
    );
  }

  Future<void> _loadOlder() async {
    final room = _client.room(widget.roomId);
    if (_loadingTimeline != null ||
        !_currentView ||
        room == null ||
        room.invited) {
      return;
    }
    final generation = _viewGeneration;
    final client = _client;
    final roomId = widget.roomId;
    if (!client.hasOlder(roomId)) return;
    final timeline = client.timeline(roomId);
    bool pending() =>
        mounted &&
        identical(generation, _viewGeneration) &&
        identical(_loadingTimeline, timeline);
    setState(() => _loadingTimeline = timeline);
    try {
      final more = await client.loadOlder(roomId);
      // An unrelated sync notification must not keep walking empty pages.
      // A new timeline can still load automatically after a gap.
      if (pending()) {
        _emptyPageTimeline = more && timeline.isEmpty ? timeline : null;
      }
    } catch (error) {
      if (pending() && _canAct(generation)) {
        _show('Could not load history: $error');
      }
    } finally {
      if (pending()) {
        setState(() => _loadingTimeline = null);
        _scheduleRead();
      }
    }
  }

  Future<void> _followQuote(
    Object generation,
    MatrixTimeline timeline,
    MatrixTimelineItem item,
    MatrixHistoryMatch? destination,
  ) async {
    final id = item.replyToEventId;
    final origin = MatrixHistoryMatch.loaded(timeline, item);
    if (id == null || origin == null) return;
    bool current() {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      return (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
          _canAct(generation) &&
          _roomDialog == null &&
          identical(timeline, _client.loadedTimeline(widget.roomId)) &&
          item.replyToEventId == id &&
          origin.current(timeline);
    }

    if (!current()) return;
    if (destination == null) {
      if (_loadingTimeline != null ||
          !_client.hasOlder(widget.roomId) ||
          !timeline.mayLoadQuote(id)) {
        return;
      }
      // One explicit page per tap. Stay on the reply until its original
      // arrives, without reading newer messages or walking history.
      setState(() {
        _historyAnchor = origin;
        _replyOrigin = null;
      });
      await _loadOlder();
      if (!current() || !identical(origin, _historyAnchor)) return;
      final loaded = timeline[id];
      if (loaded == null) return;
      destination = MatrixHistoryMatch.loaded(timeline, loaded);
    }
    if (destination == null ||
        destination.item.eventId != id ||
        !destination.current(timeline)) {
      return;
    }
    setState(() {
      _replyOrigin = origin;
      _historyAnchor = destination;
    });
  }

  Future<void> _answerInvite(Object generation, {required bool accept}) async {
    if (!_canAct(generation) ||
        _handlingInvite ||
        _client.room(widget.roomId)?.invited != true) {
      return;
    }
    final client = _client;
    final session = _boundSession;
    final roomId = widget.roomId;
    setState(() {
      _handlingInvite = true;
      _acceptingInvite = accept;
    });
    try {
      if (accept) {
        await client.join(roomId);
      } else {
        await client.leave(roomId);
        _popAfterLeave(client, roomId, session);
      }
    } catch (error) {
      if (mounted && identical(generation, _viewGeneration)) {
        _acceptingInvite = false;
        if (_canAct(generation)) {
          _show(
            accept ? 'Could not join: $error' : 'Could not decline: $error',
          );
        }
      }
    } finally {
      if (mounted && identical(generation, _viewGeneration)) {
        setState(() => _handlingInvite = false);
      }
    }
  }

  bool _canCompose(Object generation, Object intent) {
    final state = WidgetsBinding.instance.lifecycleState;
    return !_sending &&
        identical(intent, _composerIntent) &&
        (state == null || state == AppLifecycleState.resumed) &&
        _canAct(generation) &&
        _client.room(widget.roomId)?.invited == false;
  }

  void _finishComposition({required bool sent}) {
    _composerIntent = Object();
    _retry = null;
    if (_editing != null) {
      _composer.text = _beforeEdit ?? '';
    } else if (sent) {
      _composer.clear();
    }
    _beforeEdit = null;
    _replyTo = null;
    _thread = null;
    _editing = null;
    _editingRevision = null;
    _replyRevision = null;
    _targetRoom = null;
    final deferred = _deferredDraft;
    _deferredDraft = null;
    if (deferred != null && _composer.text.isEmpty) _restoreDraft(deferred);
    _draft?.replace(_composer.text);
  }

  Future<void> _send(Object generation, Object intent) async {
    if (!_canCompose(generation, intent)) {
      return;
    }
    finishComposerLinks(_composer);
    final body = _composer.text.trim();
    if (body.isEmpty) return;
    _typing?.stop();
    final editing = _editing;
    final reply = _replyTo;
    final thread = _thread;
    if (thread?.current(_client.loadedTimeline(widget.roomId)) == false ||
        ((editing != null || reply != null) &&
            !identical(_targetRoom, _client.roomIncarnation(widget.roomId))) ||
        (editing != null &&
            (!_actionsFor(editing).contains(MessageAction.edit) ||
                editing.contentRevision != _editingRevision)) ||
        (reply != null &&
            (!_actionsFor(reply).contains(MessageAction.reply) ||
                reply.contentRevision != _replyRevision))) {
      _show(l10nOf(context).uiUnavailable2C9C1F);
      return;
    }
    final draft = _composer.value;
    final timeline = _client.loadedTimeline(widget.roomId);
    setState(() {
      _sending = true;
      _sendFailure = null;
    });
    try {
      final attempt = _retry = _client.prepareText(
        widget.roomId,
        body,
        editing: editing?.eventId,
        replyTo: thread == null ? reply?.eventId : null,
        thread: thread,
        retry: _retry,
        draft: _draft,
      );
      // Save the transaction with the text if the process exits mid-send.
      unawaited(_draft?.flush());
      await attempt.send();
      final unchanged = identical(attempt, _retry);
      if (unchanged) _retry = null;
      // A sync gap does not undo a successful plain send. Only replies
      // and edits refer to specific items in the replaced timeline.
      if (mounted &&
          identical(generation, _viewGeneration) &&
          _currentView &&
          (identical(_composer.value, draft) || unchanged) &&
          identical(_editing, editing) &&
          identical(_replyTo, reply) &&
          identical(_thread, thread) &&
          ((editing == null && reply == null) ||
              identical(_client.loadedTimeline(widget.roomId), timeline))) {
        setState(() => _finishComposition(sent: true));
        unawaited(_draft?.flush());
      }
    } catch (error) {
      if (_canAct(generation)) _sendFailure = 'Not sent: $error';
    } finally {
      if (mounted && identical(generation, _viewGeneration)) {
        setState(() => _sending = false);
      }
    }
  }

  Set<MessageAction> _actionsFor(MatrixTimelineItem item) =>
      matrixMessageActions(
        _client,
        widget.roomId,
        item,
        canForwardToConest: forwardTextToConest != null,
      );

  Future<bool> _attachmentPrompt(
    Object generation,
    WidgetBuilder builder,
  ) async {
    if (!_canAct(generation) || _roomDialog != null) return false;
    final dialog = DialogRoute<bool>(context: context, builder: builder);
    // Keep sends locked, but do not animate an upload behind a prompt
    // that may remain open indefinitely.
    setState(() => _roomDialog = dialog);
    try {
      final consent = await Navigator.of(
        context,
        rootNavigator: true,
      ).push(dialog);
      return consent == true && _canAct(generation);
    } finally {
      if (mounted && identical(_roomDialog, dialog)) {
        setState(() => _roomDialog = null);
      }
    }
  }

  bool get _canAttach {
    if (_editing != null) return false;
    final reply = _replyTo;
    if (reply == null) return true;
    return identical(_targetRoom, _boundRoom) &&
        reply.contentRevision == _replyRevision &&
        _client.canReplyWithAttachment(
          widget.roomId,
          replyTo: _thread == null ? reply : null,
          thread: _thread,
        );
  }

  Future<void> _attach(Object generation, Object intent) async {
    if (!_canCompose(generation, intent) || !_canAttach) return;
    final client = _client;
    final roomId = widget.roomId;
    final reply = _replyTo;
    final thread = _thread;
    bool current() {
      final state = WidgetsBinding.instance.lifecycleState;
      return (state == null || state == AppLifecycleState.resumed) &&
          _canAct(generation) &&
          identical(intent, _composerIntent) &&
          _canAttach &&
          client.room(roomId)?.invited == false;
    }

    final labels = l10nOf(context);
    setState(() {
      _sending = true;
      _pickingAttachment = true;
      _sendFailure = null;
    });
    try {
      final picked = await widget.pickAttachment();
      if (!current()) return;
      // The room is visible again even if the upload will take minutes.
      _pickingAttachment = false;
      _scheduleRead();
      final file = picked?.files.singleOrNull;
      if (file == null) return;
      final path = file.path;
      if (path == null || path.trim().isEmpty) {
        _sendFailure = labels.uiValueLocalFilePathUnavailable217177(
          labels.uiFile2C3CAF,
        );
        return;
      }
      String? caption;
      if (client.supportsAttachmentCaptions) {
        // A draft belongs to the room composer. Only text explicitly entered
        // in this review is included with the selected attachment.
        var text = '';
        final destination = client.room(roomId)?.name ?? roomId;
        void decide(BuildContext context, bool accepted) {
          // A second tap must not answer the metadata prompt behind this one.
          if (context.mounted &&
              _roomDialog?.isCurrent == true &&
              identical(ModalRoute.of(context), _roomDialog)) {
            Navigator.pop(context, accepted);
          }
        }

        final accepted = await _attachmentPrompt(
          generation,
          (context) => AlertDialog(
            scrollable: true,
            title: Text(labels.uiSendViaMatrix062A08),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(destination),
                if (reply != null)
                  Text(
                    '↳ ${_preview(reply)}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                const SizedBox(height: 8),
                Text(file.name),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('matrix-attachment-caption'),
                  decoration: InputDecoration(
                    labelText: labels.uiCaption3428D9,
                  ),
                  minLines: 1,
                  maxLines: 5,
                  onChanged: (value) => text = value,
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => decide(context, false),
                child: Text(labels.actionCancel),
              ),
              FilledButton(
                key: const ValueKey('matrix-attachment-send'),
                onPressed: () => decide(context, true),
                child: Text(labels.uiSendViaMatrix638038),
              ),
            ],
          ),
        );
        if (!accepted || !current()) return;
        if (text.trim().isNotEmpty) caption = text;
      }
      final sent = await client.sendFile(
        roomId,
        path: path,
        name: file.name,
        mimeType: _mimeFor(file.name),
        caption: caption,
        replyTo: thread == null ? reply : null,
        thread: thread,
        visible: current,
        confirm: (partial) => _attachmentPrompt(
          generation,
          (_) =>
              FileMetadataConsentDialog(fileName: file.name, partial: partial),
        ),
      );
      // The upload does not include composer text. Leave any unsent text
      // attached to the same reply, including typing during the upload.
      if (sent != null &&
          reply != null &&
          mounted &&
          identical(generation, _viewGeneration) &&
          identical(intent, _composerIntent) &&
          _currentView &&
          _composer.text.isEmpty) {
        setState(() => _finishComposition(sent: true));
      }
    } catch (error) {
      if (mounted && current()) {
        // Platform errors may include full paths and private server details.
        _sendFailure = _pickingAttachment
            ? labels.uiCouldNotOpenFilePicker8FF0C0(labels.uiUnavailable2C9C1F)
            : labels.uiCouldNotSendAttachmentValueEFF771(
                _mediaFailure(context, error),
              );
      }
    } finally {
      if (mounted && identical(generation, _viewGeneration)) {
        setState(() {
          _pickingAttachment = false;
          _sending = false;
        });
      }
    }
  }

  Widget _fileRow(MatrixTimelineItem item, Color color) {
    final old = _downloads[item];
    final download = old != null && old.revision == item.contentRevision
        ? old
        : _downloads[item] = _MatrixDownload(item.contentRevision);
    final generation = _viewGeneration;
    return _MatrixFile(
      item: item,
      color: color,
      download: download,
      onPlay:
          ExternalVideoScreen.supported &&
              (MatrixRoomMedia.canPreviewVideo(item) ||
                  MatrixRoomMedia.canPreviewAudio(item))
          ? () => _playMedia(generation, item, download)
          : null,
      onDownload: () => _saveFile(generation, item, download),
    );
  }

  Future<void> _playMedia(
    Object generation,
    MatrixTimelineItem item,
    _MatrixDownload download,
  ) async {
    final state = WidgetsBinding.instance.lifecycleState;
    if (!_canAct(generation) ||
        _pickingAttachment ||
        state != null && state != AppLifecycleState.resumed ||
        download.value.busy ||
        item.contentRevision != download.revision ||
        !ExternalVideoScreen.supported) {
      return;
    }
    final media = MatrixRoomMedia(_client, widget.roomId, item);
    final audio = item.kind == MatrixItemKind.audio;
    if (media.client.canPlayMedia?.call() == false) {
      final labels = l10nOf(context);
      _show(labels.uiPlaybackFailedValue1C0E1A(labels.uiUnavailable2C9C1F));
      return;
    }
    final session = Listenable.merge([
      media.client,
      media.client.playbackChanges,
    ]);
    bool current() =>
        mounted &&
        identical(generation, _viewGeneration) &&
        _currentView &&
        media.current &&
        media.client.canPlayMedia?.call() != false;
    if (!current()) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        allowSnapshotting: false,
        builder: (_) => ExternalVideoScreen(
          session: session,
          keyPrefix: audio ? 'matrix-audio' : 'matrix-video',
          audio: audio,
          current: current,
          prepare: (active) async {
            final file = audio
                ? await media.audio(active)
                : await media.video(active);
            if (!active()) return null;
            return VideoPlayerController.file(file);
          },
        ),
      ),
    );
  }

  Future<void> _saveFile(
    Object generation,
    MatrixTimelineItem item,
    _MatrixDownload download,
  ) async {
    bool visible() {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      return !_pickingAttachment &&
          (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
          _canAct(generation);
    }

    if (download.value.busy ||
        download.value.savedPath != null ||
        item.contentRevision != download.revision ||
        !visible()) {
      return;
    }
    final media = MatrixRoomMedia(_client, widget.roomId, item);
    if (!media.current) return;
    download.value = (busy: true, savedPath: null);
    String? savedPath;
    try {
      final target = await media.save(_downloadDirectory, visible: visible);
      if (target != null && visible() && media.current) savedPath = target.path;
    } catch (error) {
      if (mounted && visible() && media.current) {
        _show(
          l10nOf(
            context,
          ).uiDownloadFailedValueB18BB6(_mediaFailure(context, error)),
        );
      }
    } finally {
      download.value = (busy: false, savedPath: savedPath);
    }
  }

  Future<void> _addReaction(
    Object generation,
    MatrixTimelineItem item,
    int revision,
    String key,
  ) async {
    if (!_canAct(generation) ||
        item.contentRevision != revision ||
        !_actionsFor(item).contains(MessageAction.react) ||
        item.reactions[key]?.contains(_client.userId) != false) {
      return;
    }
    try {
      await _client.react(widget.roomId, item.eventId, key);
    } catch (error) {
      if (_canAct(generation)) _show('$error');
    }
  }

  Future<void> _editCaption(Object generation, MatrixTimelineItem item) async {
    if (!_canAct(generation) || _roomDialog != null || _sending) return;
    final edit = _client.prepareCaptionEdit(widget.roomId, item);
    if (edit == null) return;
    final labels = l10nOf(context);
    final roomName = _client.room(widget.roomId)?.name ?? widget.roomId;
    var next = edit.caption;
    var saving = false;
    String? failure;
    late final DialogRoute<Object> dialog;
    bool active() =>
        mounted &&
        identical(generation, _viewGeneration) &&
        identical(_roomDialog, dialog) &&
        dialog.isActive;
    dialog = DialogRoute<Object>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          Future<void> save() async {
            final state = WidgetsBinding.instance.lifecycleState;
            if (!active() ||
                !dialog.isCurrent ||
                !_currentView ||
                _leaving ||
                (state != null && state != AppLifecycleState.resumed) ||
                saving ||
                !edit.canSave(next)) {
              return;
            }
            update(() {
              saving = true;
              failure = null;
            });
            try {
              await edit.save(next);
              if (!active()) return;
              if (dialog.isCurrent) {
                dialog.navigator?.pop();
              } else {
                dialog.navigator?.removeRoute(dialog);
              }
            } catch (error) {
              if (!active() || !context.mounted) return;
              update(() {
                saving = false;
                failure = _mediaFailure(context, error);
              });
            }
          }

          return AlertDialog(
            scrollable: true,
            title: Text(labels.uiCaption3428D9),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(roomName),
                Text(edit.fileName),
                const SizedBox(height: 12),
                TextFormField(
                  key: const ValueKey('matrix-edit-caption'),
                  initialValue: edit.caption,
                  autofocus: true,
                  enabled: !saving,
                  minLines: 1,
                  maxLines: 5,
                  decoration: InputDecoration(
                    labelText: labels.uiCaption3428D9,
                    errorText: failure,
                  ),
                  onChanged: (value) => update(() {
                    next = value.trim().isEmpty ? null : value;
                    failure = null;
                  }),
                ),
                if (saving) const LinearProgressIndicator(),
              ],
            ),
            actions: [
              TextButton(
                onPressed: saving
                    ? null
                    : () {
                        if (active() && dialog.isCurrent) {
                          dialog.navigator?.pop();
                        }
                      },
                child: Text(labels.actionCancel),
              ),
              FilledButton(
                key: const ValueKey('matrix-save-caption'),
                onPressed: !saving && edit.canSave(next) ? save : null,
                child: Text(
                  next == null && edit.caption != null
                      ? labels.uiRemoveE96390
                      : labels.uiSaveEFC007,
                ),
              ),
            ],
          );
        },
      ),
    );
    _captionEdit = edit;
    _roomDialog = dialog;
    try {
      await Navigator.of(context, rootNavigator: true).push(dialog);
    } finally {
      if (identical(_captionEdit, edit)) _captionEdit = null;
      if (identical(_roomDialog, dialog)) _roomDialog = null;
    }
  }

  Future<void> _actions(
    Object generation,
    MatrixTimelineItem item,
    int revisionAtOpen,
  ) async {
    if (!_canAct(generation) || item.contentRevision != revisionAtOpen) return;
    final available = _actionsFor(item);
    if (available.isEmpty) return;
    final bodyAtOpen = item.body;
    final kindAtOpen = item.kind;
    final roomAtOpen = _client.roomIncarnation(widget.roomId);
    final timelineAtOpen = _client.loadedTimeline(widget.roomId);
    final userAtOpen = _client.userId;
    final startThread =
        _client.supportsThreads &&
        item.canStartThread &&
        timelineAtOpen?.thread(item.eventId) == null;
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            if (available.contains(MessageAction.react))
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (final key in const ['👍', '❤️', '😂', '😮', '😢'])
                      IconButton(
                        onPressed: () => Navigator.pop(context, 'react:$key'),
                        icon: Text(key, style: const TextStyle(fontSize: 24)),
                      ),
                  ],
                ),
              ),
            if (!_sending && available.contains(MessageAction.reply))
              ListTile(
                leading: const Icon(Icons.reply),
                title: Text(
                  item.threadRoot == null
                      ? l10nOf(context).menuReply
                      : _client.supportsThreads
                      ? 'Reply in thread'
                      : 'Reply in room',
                ),
                onTap: () => Navigator.pop(context, 'reply'),
              ),
            if (!_sending &&
                startThread &&
                available.contains(MessageAction.reply))
              ListTile(
                key: const ValueKey('matrix-thread-start'),
                leading: const Icon(Icons.forum_outlined),
                title: const Text('Start thread'),
                onTap: () => Navigator.pop(context, 'thread'),
              ),
            if (available.contains(MessageAction.copyText))
              ListTile(
                leading: const Icon(Icons.copy),
                title: Text(l10nOf(context).uiCopyText06A76C),
                onTap: () => Navigator.pop(context, 'copy'),
              ),
            if (available.contains(MessageAction.forwardTextToConest))
              ListTile(
                key: const ValueKey('matrix-forward'),
                leading: const Icon(Icons.forward_outlined),
                title: Text(l10nOf(context).menuForward),
                onTap: () => Navigator.pop(context, 'forward'),
              ),
            if (!_sending && available.contains(MessageAction.edit))
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: Text(
                  item.kind == MatrixItemKind.text
                      ? l10nOf(context).menuEdit
                      : l10nOf(context).uiCaption3428D9,
                ),
                onTap: () => Navigator.pop(context, 'edit'),
              ),
            if (available.contains(MessageAction.deleteForEveryone))
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: Text(l10nOf(context).uiDeleteForEveryoneE055A8),
                onTap: () => Navigator.pop(context, 'delete'),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    final action = switch (choice) {
      'reply' || 'thread' => MessageAction.reply,
      'edit' => MessageAction.edit,
      'copy' => MessageAction.copyText,
      'forward' => MessageAction.forwardTextToConest,
      'delete' => MessageAction.deleteForEveryone,
      _ when choice.startsWith('react:') => MessageAction.react,
      _ => null,
    };
    if (action == null ||
        !_canAct(generation) ||
        roomAtOpen == null ||
        !identical(roomAtOpen, _client.roomIncarnation(widget.roomId)) ||
        !identical(timelineAtOpen, _client.loadedTimeline(widget.roomId)) ||
        _client.userId != userAtOpen ||
        item.body != bodyAtOpen ||
        item.kind != kindAtOpen ||
        item.contentRevision != revisionAtOpen ||
        !_actionsFor(item).contains(action)) {
      return;
    }
    try {
      switch (choice) {
        case 'thread':
          if (startThread && timelineAtOpen?.thread(item.eventId) == null) {
            _startReply(item, inThread: true);
          }
        case 'reply':
          _startReply(item);
        case 'edit':
          if (_sending) return;
          if (kindAtOpen != MatrixItemKind.text) {
            await _editCaption(generation, item);
            return;
          }
          setState(() {
            _composerIntent = Object();
            _retry = null;
            _beforeEdit ??= _replyTo == null ? _composer.text : '';
            _editing = item;
            _editingRevision = item.contentRevision;
            _replyRevision = null;
            _targetRoom = _client.roomIncarnation(widget.roomId);
            _replyTo = null;
            _thread = null;
            _composer.text = item.body;
          });
        case 'copy':
          await Clipboard.setData(ClipboardData(text: item.body));
        case 'forward':
          await forwardTextToConest?.call(context, item.body);
        case 'delete':
          await _client.redact(widget.roomId, item.eventId);
        default:
          if (choice.startsWith('react:')) {
            await _client.toggleReaction(
              widget.roomId,
              item.eventId,
              choice.substring(6),
            );
          }
      }
    } catch (error) {
      if (_canAct(generation)) _show('$error');
    }
  }

  void _startReply(
    MatrixTimelineItem item, {
    bool inThread = false,
    MatrixThreadReply? selected,
  }) {
    if (_sending) return;
    final timeline = _client.loadedTimeline(widget.roomId);
    if (timeline == null) return;
    final threaded =
        selected != null ||
        inThread ||
        (item.threadRoot != null && _client.supportsThreads);
    final thread =
        selected ??
        (threaded ? MatrixThreadReply.select(timeline, item) : null);
    if (threaded &&
        (!_client.supportsThreads ||
            thread == null ||
            !thread.current(timeline))) {
      _show(
        'The original thread message is unavailable. Try loading earlier messages.',
      );
      return;
    }
    setState(() {
      _composerIntent = Object();
      _retry = null;
      _thread = thread;
      _replyTo = item;
      if (_editing != null) _composer.text = _beforeEdit ?? '';
      _beforeEdit = null;
      _editing = null;
      _editingRevision = null;
      _replyRevision = item.contentRevision;
      _targetRoom = _client.roomIncarnation(widget.roomId);
    });
  }

  Future<void> _openThread(
    Object generation,
    MatrixTimeline timeline,
    MatrixTimelineItem item,
    int revision,
    String root,
  ) async {
    final client = _client;
    final roomId = widget.roomId;
    bool current() =>
        mounted &&
        identical(generation, _viewGeneration) &&
        _currentView &&
        identical(client.loadedTimeline(roomId), timeline);
    if (!_canAct(generation) ||
        !current() ||
        _roomDialog != null ||
        _sending ||
        revision != item.contentRevision ||
        timeline.thread(root) == null) {
      return;
    }
    final route = _roomDialog = MaterialPageRoute<MatrixThreadReply>(
      builder: (_) => _MatrixThreadScreen(
        client: client,
        timeline: timeline,
        rootId: root,
        current: current,
      ),
    );
    try {
      final reply = await Navigator.of(context).push(route);
      if (reply == null) return;
      await route.completed;
      if (_canAct(generation) &&
          current() &&
          reply.current(timeline) &&
          _actionsFor(reply.target).contains(MessageAction.reply)) {
        _startReply(reply.target, selected: reply);
      }
    } finally {
      if (identical(_roomDialog, route)) _roomDialog = null;
    }
  }

  Future<void> _searchHistory(Object generation) async {
    if (!_canAct(generation) ||
        _roomDialog != null ||
        _sending ||
        _client.room(widget.roomId)?.invited != false) {
      return;
    }
    final client = _client;
    final roomId = widget.roomId;
    final route = _roomDialog = MaterialPageRoute<MatrixHistorySelection>(
      allowSnapshotting: false,
      builder: (_) => MatrixHistoryScreen(
        client: client,
        roomId: roomId,
        current: () =>
            mounted && identical(generation, _viewGeneration) && _currentView,
      ),
    );
    try {
      final selection = await Navigator.of(context).push(route);
      if (selection == null) return;
      await route.completed;
      if (!_canAct(generation)) return;
      final match = selection.match;
      if (!selection.reply) {
        // Stay in history even if an edit or sync gap invalidated the
        // destination while the search route was closing.
        setState(() {
          _replyOrigin = null;
          _historyAnchor = match;
        });
        return;
      }
      final timeline = client.loadedTimeline(roomId);
      if (timeline != null &&
          match.current(timeline) &&
          _actionsFor(match.item).contains(MessageAction.reply)) {
        _startReply(match.item);
      }
    } finally {
      if (identical(_roomDialog, route)) {
        _roomDialog = null;
        if (_historyAnchor == null) _scheduleRead();
      }
    }
  }

  void _closeRoomDialog() {
    final dialog = _roomDialog;
    if (dialog == null) return;
    _roomDialog = null;
    _captionEdit = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
  }

  // A successful leave retires this view before the future completes.
  // Never pop a replacement room, profile, or unrelated route.
  void _popAfterLeave(
    MatrixClientService client,
    String roomId,
    Object? session,
  ) {
    if (mounted &&
        _retired &&
        identical(_client, client) &&
        widget.roomId == roomId &&
        identical(client.sessionIncarnation, session) &&
        client.room(roomId) == null &&
        allContainingRoutesCurrent(context) &&
        Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _leaveRoom(Object generation, MatrixLeaveReview plan) async {
    if (!_canAct(generation) || _sending || plan.roomId != widget.roomId) {
      return;
    }
    final client = _client;
    final session = _boundSession;
    setState(() => _leaving = true);
    try {
      await client.leaveJoinedRoom(plan);
      _popAfterLeave(client, plan.roomId, session);
    } catch (_) {
      if (mounted &&
          identical(generation, _viewGeneration) &&
          _currentView &&
          allContainingRoutesCurrent(context)) {
        _show(
          'Leave could not be confirmed. Check your rooms before retrying.',
        );
      }
    } finally {
      if (mounted && identical(generation, _viewGeneration)) {
        setState(() => _leaving = false);
      }
    }
  }

  bool _canType(Object generation) {
    final state = WidgetsBinding.instance.lifecycleState;
    return _canAct(generation) &&
        !_sending &&
        !_pickingAttachment &&
        (state == null || state == AppLifecycleState.resumed);
  }

  Future<void> _enableTyping(Object generation, Object membership) async {
    if (!_canType(generation) || _typing != null) return;
    try {
      final editor = await _client.shareTyping(widget.roomId, membership);
      if (!_canType(generation) || _typing != null) {
        editor.close();
        return;
      }
      setState(() => _typing = editor);
    } catch (_) {
      if (_canType(generation)) _show('Could not enable typing notices.');
    }
  }

  void _typed(Object generation, MatrixTypingSession editor, bool hasInput) {
    if (!identical(_typing, editor) || !_canType(generation)) return;
    final sending = editor.edited(hasInput);
    if (sending == null) return;
    unawaited(
      sending.then((ok) {
        if (ok || !mounted || !identical(_typing, editor)) return;
        editor.close();
        setState(() => _typing = null);
        if (_canType(generation)) {
          _show('Could not share typing. Sharing is off.');
        }
      }),
    );
  }

  Future<void> _showDetails(Object generation) async {
    final membership = _boundRoom;
    if (membership == null || _roomDialog != null || !_canAct(generation)) {
      return;
    }
    final client = _client;
    final roomId = widget.roomId;
    final dialog = _roomDialog = DialogRoute<Object>(
      context: context,
      builder: (_) => MatrixRoomDetails(
        client: client,
        roomId: roomId,
        membership: membership,
        sharingTyping: _typing != null,
        current: () =>
            mounted && identical(generation, _viewGeneration) && _currentView,
      ),
    );
    try {
      final saved = await Navigator.of(
        context,
        rootNavigator: true,
      ).push(dialog);
      if (saved is MatrixRosterDestination &&
          mounted &&
          _canAct(generation) &&
          saved.current(client)) {
        final palette = widget.palette;
        await Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => MatrixRoomScreen(
              client: client,
              roomId: saved.roomId,
              palette: palette,
              directDestination: saved,
            ),
          ),
        );
      } else if (saved == MatrixTypingChoice.enable) {
        await _enableTyping(generation, membership);
      } else if (saved == MatrixTypingChoice.disable && _canAct(generation)) {
        _typing?.close();
        setState(() => _typing = null);
      } else if (saved is MatrixLeaveReview) {
        await _leaveRoom(generation, saved);
      } else if (saved == true && _canAct(generation)) {
        _show('Room priority sent to Matrix.');
      }
    } finally {
      if (identical(_roomDialog, dialog)) _roomDialog = null;
    }
  }

  void _show(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final palette = widget.palette;
    if (!_currentView) {
      return Scaffold(
        appBar: widget.directDestination == null ? null : AppBar(),
        body: Center(child: Text(l10nOf(context).uiUnavailable2C9C1F)),
      );
    }
    final room = _client.room(widget.roomId);
    final partner = _partner;
    final generation = _viewGeneration;
    final intent = _composerIntent;
    final target = _editing ?? _replyTo;
    final timeline = _client.timeline(widget.roomId);
    _rendered = _display(timeline, room);
    // Capture one opening boundary per room visit. A sync refresh must
    // never pull a reader away from the latest messages or an older page.
    if (_rows == null) {
      _historyAnchor = widget.initialMessage;
      _readThrough = _historyAnchor == null ? room?.readThrough : null;
    }
    final rows = timeline.displayRows(
      showMembership: _client.showMembershipEvents,
      reuse: _rows,
    );
    _rows = rows;
    final readThrough = _readThrough;
    final owner = _client.userId;
    final previous = _historyAnchor;
    if (readThrough != null &&
        owner != null &&
        (previous == null ||
            previous.firstUnread && !previous.current(timeline))) {
      _historyAnchor = MatrixHistoryMatch.unread(
        timeline,
        rows,
        readThrough,
        owner,
      );
    }
    final anchor = _historyAnchor;
    final origin = _replyOrigin;
    bool historyCurrent() =>
        _canAct(generation) &&
        _roomDialog == null &&
        readThrough == _readThrough &&
        identical(anchor, _historyAnchor) &&
        identical(timeline, _client.loadedTimeline(widget.roomId));
    final count = _displayCount(timeline, rows);
    final holding = _holdingLatest = count < rows.length;
    _newestContext = null;
    final newest = _renderedNewest = count == 0 ? null : rows[count - 1];
    _renderedRevision = _renderedNewest?.contentRevision;
    // The newest row can become an older row on the next sync. Give all
    // rows the same shape so the thumbnail or expanded group moves with it.
    Widget keyedRow(int index, MatrixTimelineItem anchor, Widget child) =>
        Builder(
          key: ObjectKey(anchor),
          builder: (context) {
            if (index == 0) _newestContext = context;
            return child;
          },
        );
    final editor = _typing;
    if (allContainingRoutesCurrent(context)) _scheduleRead();
    return Scaffold(
      backgroundColor: palette.appBackground,
      appBar: courierRoomHeader(
        context,
        palette: palette,
        title: room?.name ?? widget.roomId,
        seed: 'matrix:${widget.roomId}',
        network: l10nOf(context).uiMatrix58947E,
        status: room?.invited == false
            ? MatrixTypingStatus(
                key: ObjectKey(_boundRoom),
                client: _client,
                membership: _boundRoom!,
                roomId: widget.roomId,
              )
            : null,
        badge: room?.encrypted == true
            ? Tooltip(
                message: l10nOf(context).uiEndToEndEncryptedMatrix9E4418,
                child: Icon(
                  Icons.lock_outline,
                  size: 16,
                  color: palette.success,
                ),
              )
            : null,
        actions: [
          if (room?.invited == false)
            IconButton(
              key: const ValueKey('matrix-room-search'),
              tooltip: l10nOf(context).actionSearch,
              icon: const Icon(Icons.search),
              onPressed: _sending || _leaving
                  ? null
                  : () => _searchHistory(generation),
            ),
          IconButton(
            key: const ValueKey('matrix-room-details'),
            tooltip: 'Room details',
            icon: const Icon(Icons.info_outline),
            onPressed: _sending || _leaving
                ? null
                : () => _showDetails(generation),
          ),
          if (partner != null)
            _partnerState?.verified == true
                ? Tooltip(
                    key: const ValueKey('matrix-partner-verified'),
                    message: l10nOf(context).uiVerifiedAED3B8,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Icon(Icons.verified_user, color: palette.success),
                    ),
                  )
                : IconButton(
                    key: const ValueKey('matrix-verify-partner'),
                    tooltip: l10nOf(
                      context,
                    ).uiVerifyValue1B6B79(room?.name ?? partner),
                    icon: const Icon(Icons.gpp_maybe_outlined),
                    onPressed: () => _verifyPartner(generation, partner),
                  ),
        ],
      ),
      body: Column(
        children: [
          if (partner != null && _partnerState?.verified != true)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                room?.encrypted == true
                    ? l10nOf(context).uiMessagesAreEndToEndE786B5(
                        (room?.name ?? _partner).toString(),
                      )
                    : l10nOf(context).uiThisChatIsNotEncrypted799D99,
                style: TextStyle(color: palette.textMuted, fontSize: 12),
              ),
            ),
          if (room?.invited == true)
            _InviteBanner(
              palette: palette,
              onAccept: _handlingInvite
                  ? null
                  : () => _answerInvite(generation, accept: true),
              onDecline: _handlingInvite
                  ? null
                  : () => _answerInvite(generation, accept: false),
            ),
          Expanded(
            child: SizedBox.expand(
              key: _viewportKey,
              child: _RoomHistory(
                key: ValueKey((generation, timeline)),
                controller: _scroll,
                timeline: timeline,
                rows: rows,
                count: count,
                anchor: anchor,
                awaitingUnread: readThrough != null && anchor == null,
                earlier:
                    !_client.hasOlder(widget.roomId) || _loadingTimeline != null
                    ? null
                    : () {
                        if (historyCurrent()) unawaited(_loadOlder());
                      },
                loading: _loadingTimeline != null,
                backToReply: origin == null || !origin.current(timeline)
                    ? null
                    : () {
                        if (!historyCurrent() ||
                            !identical(origin, _replyOrigin) ||
                            !origin.current(timeline)) {
                          return;
                        }
                        setState(() {
                          _replyOrigin = null;
                          _historyAnchor = origin;
                        });
                      },
                latest: () {
                  if (!historyCurrent()) return;
                  if (holding) {
                    if (_holdingLatest &&
                        identical(newest, _renderedNewest) &&
                        _scroll.hasClients) {
                      _scroll.jumpTo(0);
                    }
                    return;
                  }
                  setState(() {
                    _replyOrigin = null;
                    _readThrough = null;
                    _historyAnchor = null;
                  });
                },
                itemBuilder: (context, index) {
                  if (index == count) {
                    if (room?.invited == true ||
                        !_client.hasOlder(widget.roomId)) {
                      return const SizedBox(height: 8);
                    }
                    return Center(
                      child: TextButton(
                        onPressed: _loadingTimeline != null
                            ? null
                            : () {
                                if (_canAct(generation) &&
                                    identical(
                                      timeline,
                                      _client.loadedTimeline(widget.roomId),
                                    )) {
                                  unawaited(_loadOlder());
                                }
                              },
                        child: Text(
                          _loadingTimeline != null
                              ? l10nOf(context).uiLoading33CE41
                              : l10nOf(context).uiLoadEarlierMessages4AC08D,
                        ),
                      ),
                    );
                  }
                  final row = count - 1 - index;
                  final item = rows[row];
                  if (item.kind == MatrixItemKind.membership) {
                    final group = rows.membershipAt(row);
                    return keyedRow(
                      index,
                      group.anchor,
                      _MembershipSummary(items: group.items),
                    );
                  }
                  final revision = item.contentRevision;
                  final root = item.threadRoot ?? item.eventId;
                  final quoteId = item.replyToEventId;
                  final quoted = quoteId == null ? null : timeline[quoteId];
                  final earlier =
                      quoteId != null &&
                      quoted == null &&
                      room?.invited == false &&
                      _client.hasOlder(widget.roomId) &&
                      timeline.mayLoadQuote(quoteId);
                  final destination = quoted == null || identical(item, quoted)
                      ? null
                      : MatrixHistoryMatch.loaded(timeline, quoted);
                  final thread = item.threadRoot != null || item.canStartThread
                      ? timeline.thread(root)
                      : null;
                  final bubble = _MatrixBubble(
                    previousTime: row == 0 ? null : rows[row - 1].timestamp,
                    key: ValueKey((generation, item, revision)),
                    roomId: widget.roomId,
                    item: item,
                    mine: item.sender == _client.userId,
                    quoted: quoted,
                    loadingQuote: earlier && _loadingTimeline != null,
                    onQuote:
                        destination == null &&
                            (!earlier || _loadingTimeline != null)
                        ? null
                        : () {
                            if (!historyCurrent() ||
                                item.contentRevision != revision ||
                                item.replyToEventId != quoteId) {
                              return;
                            }
                            unawaited(
                              _followQuote(
                                generation,
                                timeline,
                                item,
                                destination,
                              ),
                            );
                          },
                    client: _client,
                    palette: palette,
                    buildFile: _fileRow,
                    current: () =>
                        mounted &&
                        identical(generation, _viewGeneration) &&
                        _currentView,
                    threadCount: thread?.count,
                    onThread: thread == null
                        ? null
                        : () => unawaited(
                            _openThread(
                              generation,
                              timeline,
                              item,
                              revision,
                              root,
                            ),
                          ),
                    onLongPress: () =>
                        unawaited(_actions(generation, item, revision)),
                    onReact: (key) => unawaited(
                      _addReaction(generation, item, revision, key),
                    ),
                  );
                  return keyedRow(index, item, bubble);
                },
              ),
            ),
          ),
          if (target != null)
            Container(
              color: palette.panel2,
              padding: const EdgeInsets.fromLTRB(16, 6, 4, 6),
              child: Row(
                children: [
                  Icon(
                    _editing != null
                        ? Icons.edit_outlined
                        : _thread != null
                        ? Icons.forum_outlined
                        : Icons.reply,
                    size: 18,
                    color: palette.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _editing != null
                          ? l10nOf(context).uiEditing3B9BA1
                          : _thread != null
                          ? _thread!.fallback
                                ? 'Thread · ${_preview(_thread!.root)}'
                                : 'Reply in thread · ${_preview(_thread!.target)}'
                          : l10nOf(context).uiReplyToValueValue666B4E(
                              (_shortName(_replyTo!.sender)).toString(),
                              (_preview(_replyTo!)).toString(),
                            ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: l10nOf(context).actionCancel,
                    onPressed: _sending
                        ? null
                        : () {
                            if (!_canCompose(generation, intent)) return;
                            setState(() => _finishComposition(sent: false));
                          },
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
          // A SnackBar covers the send and attachment buttons. Keep the
          // failure in this room so the draft is immediately retryable.
          if (_draftProblem)
            Text(
              'Local draft unavailable. Keep this room open to preserve your text.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (_sendFailure case final String failure)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        failure,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).closeButtonTooltip,
                    onPressed: () {
                      if (_canAct(generation) && _sendFailure == failure) {
                        setState(() => _sendFailure = null);
                      }
                    },
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
          if (room?.invited != true)
            CourierComposer(
              controller: _composer,
              enabled: !_leaving,
              onChanged: editor == null
                  ? null
                  : (text) => _typed(generation, editor, text.isNotEmpty),
              onSend: _sending || _leaving
                  ? null
                  : () => _send(generation, intent),
              palette: palette,
              leading: [
                if (editor != null)
                  IconButton(
                    key: const ValueKey('matrix-stop-sharing-typing'),
                    tooltip: 'Stop sharing when I type',
                    icon: const Icon(Icons.keyboard_outlined),
                    onPressed: () {
                      if (!_canAct(generation) || !identical(editor, _typing)) {
                        return;
                      }
                      editor.close();
                      setState(() => _typing = null);
                    },
                  ),
                IconButton(
                  tooltip: l10nOf(context).uiAttachAFileAE85E4,
                  onPressed: _sending || _leaving || !_canAttach
                      ? null
                      : () => _attach(generation, intent),
                  icon: const Icon(Icons.attach_file),
                ),
              ],
              busy: _sending && _roomDialog == null,
              textInputAction: TextInputAction.send,
            ),
        ],
      ),
    );
  }
}

/// Joins, leaves and profile changes, collapsed like other Matrix apps.
class _MembershipSummary extends StatefulWidget {
  const _MembershipSummary({required this.items});

  final Iterable<MatrixTimelineItem> items;

  @override
  State<_MembershipSummary> createState() => _MembershipSummaryState();
}

class _MembershipSummaryState extends State<_MembershipSummary> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final texts = widget.items.map((item) => item.body);
    final style = Theme.of(context).textTheme.bodySmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    final collapsed = texts.length <= 2
        ? texts.join(', ')
        : '${texts.take(2).join(', ')} and ${texts.length - 2} more';
    return InkWell(
      onTap: texts.length > 2
          ? () => setState(() => _expanded = !_expanded)
          : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
        child: Text(
          _expanded ? texts.join('\n') : collapsed,
          textAlign: TextAlign.center,
          style: style,
        ),
      ),
    );
  }
}

String _shortName(String userId) {
  final colon = userId.indexOf(':');
  return userId.startsWith('@') && colon > 1
      ? userId.substring(1, colon)
      : userId;
}

String _mediaLabel(MatrixTimelineItem item) => item.attachmentCaption != null
    ? '${item.body} · ${item.fileName}'
    : item.fileName?.isNotEmpty == true
    ? item.fileName!
    : item.body;

String _preview(MatrixTimelineItem item) => switch (item.kind) {
  MatrixItemKind.redacted => 'Message deleted',
  MatrixItemKind.undecryptable => 'Unable to decrypt',
  MatrixItemKind.image => '📷 ${_mediaLabel(item)}',
  MatrixItemKind.file ||
  MatrixItemKind.audio ||
  MatrixItemKind.video => '📎 ${_mediaLabel(item)}',
  _ => item.body,
};

/// Last message preview for chat lists.
String matrixPreview(MatrixTimelineItem item) =>
    item.kind == MatrixItemKind.membership
    ? item.body
    : '${_shortName(item.sender)}: ${_preview(item)}';

String? _mimeFor(String name) {
  final dot = name.lastIndexOf('.');
  final extension = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  return const {
    'png': 'image/png',
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'gif': 'image/gif',
    'webp': 'image/webp',
    'mp4': 'video/mp4',
    'webm': 'video/webm',
    'ogg': 'audio/ogg',
    'opus': 'audio/ogg',
    'mp3': 'audio/mpeg',
    'pdf': 'application/pdf',
    'txt': 'text/plain',
  }[extension];
}

class _InviteBanner extends StatelessWidget {
  const _InviteBanner({
    required this.palette,
    required this.onAccept,
    required this.onDecline,
  });

  final ConestPalette palette;
  final Future<void> Function()? onAccept;
  final Future<void> Function()? onDecline;

  @override
  Widget build(BuildContext context) => Container(
    color: palette.panel2,
    padding: const EdgeInsets.all(12),
    child: Row(
      children: [
        Expanded(child: Text(l10nOf(context).uiYouWereInvitedToThisE30D1E)),
        TextButton(
          onPressed: onDecline,
          child: Text(l10nOf(context).uiDeclineB59CF9),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: onAccept,
          child: Text(l10nOf(context).uiJoinE0D731),
        ),
      ],
    ),
  );
}

/// In the ordinary room keep the reverse list anchored to the newest event.
/// For a search jump, lay out in both directions from the selected event.
/// Neither direction has to measure the intervening bubbles first.
class _RoomHistory extends StatelessWidget {
  const _RoomHistory({
    super.key,
    required this.controller,
    required this.timeline,
    required this.rows,
    required this.count,
    required this.anchor,
    required this.awaitingUnread,
    required this.earlier,
    required this.loading,
    required this.backToReply,
    required this.latest,
    required this.itemBuilder,
  });

  final ScrollController controller;
  final MatrixTimeline timeline;
  final MatrixTimelineRows rows;
  final int count;
  final MatrixHistoryMatch? anchor;
  final bool awaitingUnread;
  final VoidCallback? earlier;
  final bool loading;
  final VoidCallback? backToReply;
  final VoidCallback latest;
  final IndexedWidgetBuilder itemBuilder;

  int? _rowForKey(Key key) => switch (key) {
    ObjectKey(value: final MatrixTimelineItem anchor) => rows.rowForAnchor(
      anchor,
    ),
    _ => null,
  };

  @override
  Widget build(BuildContext context) {
    final hit = anchor;
    final newest = TextButton.icon(
      key: const ValueKey('matrix-history-latest'),
      onPressed: latest,
      icon: const Icon(Icons.arrow_downward),
      label: Text(l10nOf(context).telegramLatestMessages),
    );
    if (hit == null) {
      final list = ListView.builder(
        controller: controller,
        reverse: true,
        padding: courierHistoryInsets,
        itemCount: count + (awaitingUnread ? 0 : 1),
        itemBuilder: itemBuilder,
        findChildIndexCallback: (key) {
          final row = _rowForKey(key);
          return row == null || row >= count ? null : count - 1 - row;
        },
      );
      if (!awaitingUnread) {
        return Stack(
          fit: StackFit.expand,
          children: [
            list,
            if (count < rows.length)
              Align(
                alignment: AlignmentDirectional.bottomEnd,
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(end: 12, bottom: 8),
                  child: IconButton.filledTonal(
                    key: const ValueKey('matrix-live-latest'),
                    tooltip: l10nOf(context).telegramLatestMessages,
                    icon: const Icon(Icons.vertical_align_bottom),
                    onPressed: latest,
                  ),
                ),
              ),
          ],
        );
      }
      return Column(
        children: [
          Expanded(child: list),
          const Text('Your last read position is outside this view.'),
          Wrap(
            alignment: WrapAlignment.center,
            children: [
              if (earlier != null || loading)
                TextButton.icon(
                  key: const ValueKey('matrix-unread-earlier'),
                  onPressed: earlier,
                  icon: const Icon(Icons.arrow_upward),
                  label: Text(
                    loading
                        ? l10nOf(context).uiLoading33CE41
                        : l10nOf(context).uiLoadEarlierMessages4AC08D,
                  ),
                ),
              newest,
            ],
          ),
        ],
      );
    }
    final row = hit.current(timeline)
        ? rows.rowForPosition(hit.position)
        : null;
    final target = row == null ? null : rows.length - 1 - row;
    const center = ValueKey('matrix-history-center');
    return Column(
      children: [
        Expanded(
          child: target == null || !identical(rows[row!], hit.item)
              ? Center(child: Text(l10nOf(context).uiUnavailable2C9C1F))
              : CustomScrollView(
                  key: ObjectKey(hit),
                  primary: false,
                  center: center,
                  anchor: 0.22,
                  slivers: [
                    SliverPadding(
                      padding: courierHistoryInsets.copyWith(bottom: 0),
                      sliver: SliverList.builder(
                        // Include the older-page button.
                        itemCount: row + 1,
                        findChildIndexCallback: (key) {
                          final current = _rowForKey(key);
                          return current == null || current >= row
                              ? null
                              : row - 1 - current;
                        },
                        itemBuilder: (context, index) =>
                            itemBuilder(context, target + 1 + index),
                      ),
                    ),
                    SliverPadding(
                      key: center,
                      padding: courierHistoryInsets.copyWith(top: 0),
                      sliver: SliverList.builder(
                        itemCount: target + 1,
                        findChildIndexCallback: (key) {
                          final current = _rowForKey(key);
                          return current == null || current <= row
                              ? null
                              : current - row;
                        },
                        itemBuilder: (context, index) {
                          final bubble = itemBuilder(context, target - index);
                          return index == 0
                              ? ColoredBox(
                                  key: ValueKey((
                                    'matrix-history-target',
                                    hit.item.eventId,
                                  )),
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.primary.withValues(alpha: 0.13),
                                  child: hit.firstUnread
                                      ? Column(
                                          children: [
                                            Text(
                                              l10nOf(
                                                context,
                                              ).telegramFirstUnread,
                                              key: const ValueKey(
                                                'matrix-first-unread',
                                              ),
                                              style: Theme.of(
                                                context,
                                              ).textTheme.labelLarge,
                                            ),
                                            bubble,
                                          ],
                                        )
                                      : bubble,
                                )
                              : bubble;
                        },
                      ),
                    ),
                  ],
                ),
        ),
        Wrap(
          alignment: WrapAlignment.center,
          children: [
            if (backToReply != null)
              TextButton.icon(
                key: const ValueKey('matrix-history-to-reply'),
                onPressed: backToReply,
                icon: const Icon(Icons.reply),
                label: const Text('Back to reply'),
              ),
            newest,
          ],
        ),
      ],
    );
  }
}

class _MatrixBubble extends StatelessWidget {
  const _MatrixBubble({
    super.key,
    required this.roomId,
    required this.item,
    required this.previousTime,
    required this.mine,
    required this.quoted,
    required this.loadingQuote,
    required this.onQuote,
    required this.client,
    required this.palette,
    required this.buildFile,
    required this.current,
    required this.onLongPress,
    required this.threadCount,
    required this.onThread,
    required this.onReact,
  });

  final String roomId;
  final MatrixTimelineItem item;
  final DateTime? previousTime;
  final bool mine;
  final MatrixTimelineItem? quoted;
  final bool loadingQuote;
  final VoidCallback? onQuote;
  final MatrixClientService client;
  final ConestPalette palette;
  final Widget Function(MatrixTimelineItem item, Color color) buildFile;
  final bool Function() current;
  final VoidCallback onLongPress;
  final VoidCallback? onThread;
  final int? threadCount;
  final ValueChanged<String> onReact;

  String _quoteText(BuildContext context) {
    final source = quoted;
    if (source != null) {
      return '${_shortName(source.sender)}: ${_preview(source)}';
    }
    final labels = l10nOf(context);
    final status = loadingQuote
        ? labels.uiLoading33CE41
        : onQuote == null
        ? labels.uiUnavailable2C9C1F
        : labels.uiLoadEarlierMessages4AC08D;
    return '${labels.telegramOriginalMessage} · $status';
  }

  @override
  Widget build(BuildContext context) {
    final foreground = mine ? palette.sentText(true) : palette.inboundText;
    final meta = mine ? palette.sentMeta(true) : palette.inboundMeta;
    return CourierRoomBubble(
      contentKey: ValueKey((item.eventId, item.kind, item.body)),
      palette: palette,
      outgoing: mine,
      sender: mine ? null : _shortName(item.sender),
      time: item.timestamp,
      previousTime: previousTime,
      onMenu: onLongPress,
      plainText:
          item.replyToEventId == null &&
          onThread == null &&
          item.kind == MatrixItemKind.text &&
          item.body.length <= 2048 &&
          item.reactions.isEmpty,
      trailing: [if (item.edited) Text(l10nOf(context).uiEdited0E3C32)],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (item.replyToEventId != null)
            Semantics(
              button: onQuote != null,
              label: onQuote == null || quoted == null
                  ? null
                  : 'Show quoted message',
              child: InkWell(
                key: ValueKey(('matrix-quote', item.eventId)),
                onTap: onQuote,
                child: Container(
                  constraints: onQuote == null
                      ? null
                      : const BoxConstraints(minHeight: 40),
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  padding: const EdgeInsetsDirectional.only(start: 8),
                  alignment: AlignmentDirectional.centerStart,
                  decoration: BoxDecoration(
                    border: BorderDirectional(
                      start: BorderSide(color: palette.primary, width: 3),
                    ),
                  ),
                  child: Text(
                    _quoteText(context),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: meta),
                  ),
                ),
              ),
            ),
          _content(context, foreground, meta),
          if (item.media != null &&
              item.attachmentCaption != null &&
              (item.kind == MatrixItemKind.image ||
                  item.kind == MatrixItemKind.file ||
                  item.kind == MatrixItemKind.audio ||
                  item.kind == MatrixItemKind.video))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: LinkedText(
                item.body,
                openUrl: PlatformBridge.openUrl,
                style: TextStyle(color: foreground),
              ),
            ),
          if (onThread != null)
            TextButton.icon(
              key: ValueKey('matrix-thread-${item.eventId}'),
              onPressed: onThread,
              style: TextButton.styleFrom(foregroundColor: foreground),
              icon: const Icon(Icons.forum_outlined, size: 16),
              label: Text('Thread · $threadCount'),
            ),
          if (item.reactions.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (final entry in item.reactions.entries)
                    InkWell(
                      onTap: entry.value.contains(client.userId)
                          ? null
                          : () => onReact(entry.key),
                      borderRadius: BorderRadius.circular(10),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: entry.value.contains(client.userId)
                              ? palette.primary.withValues(alpha: 0.25)
                              : palette.chipBackground,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text("${(entry.key)} ${(entry.value.length)}"),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _content(BuildContext context, Color foreground, Color meta) {
    switch (item.kind) {
      case MatrixItemKind.redacted:
        return Text(
          l10nOf(context).uiMessageDeleted3271A7,
          style: TextStyle(fontStyle: FontStyle.italic, color: meta),
        );
      case MatrixItemKind.undecryptable:
        return Text(
          l10nOf(context).uiUnableToDecryptThisMessage8A31CC,
          style: TextStyle(fontStyle: FontStyle.italic, color: meta),
        );
      case MatrixItemKind.image when item.media != null:
        return _MatrixImage(
          media: MatrixRoomMedia(client, roomId, item),
          current: current,
        );
      case MatrixItemKind.file || MatrixItemKind.audio || MatrixItemKind.video
          when item.media != null:
        return buildFile(item, foreground);
      case MatrixItemKind.emote:
        return Text(
          '* ${_shortName(item.sender)} ${item.body}',
          style: TextStyle(color: foreground, fontStyle: FontStyle.italic),
        );
      case MatrixItemKind.unsupported:
        return Text(
          item.body.isEmpty
              ? l10nOf(context).uiUnsupportedMessage9E48EB
              : item.body,
          style: TextStyle(color: meta),
        );
      default:
        return LinkedText(
          item.body,
          openUrl: PlatformBridge.openUrl,
          style: TextStyle(color: foreground),
        );
    }
  }
}

class _MatrixImage extends StatefulWidget {
  const _MatrixImage({required this.media, required this.current});
  final MatrixRoomMedia media;
  final bool Function() current;

  @override
  State<_MatrixImage> createState() => _MatrixImageState();
}

Future<Directory> _downloadDirectory() async =>
    await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory();

class _MatrixImageState extends State<_MatrixImage> {
  late final _provider = _MatrixThumbnail(widget.media, () => mounted);
  bool _open = false;

  Future<void> _zoom() async {
    if (!mounted) return;
    final media = widget.media;
    final current = widget.current;
    final state = WidgetsBinding.instance.lifecycleState;
    if (!current() ||
        _open ||
        !media.current ||
        state != null && state != AppLifecycleState.resumed ||
        !allContainingRoutesCurrent(context)) {
      return;
    }
    _open = true;
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          allowSnapshotting: false,
          builder: (_) => ExternalPhotoScreen(
            session: media.client,
            current: () => current() && media.current,
            frameKey: const ValueKey('matrix-photo-frame'),
            decode: (active) async {
              final original = await media.photo();
              if (!active()) return null;
              return decodeExternalPhoto(
                original.path,
                active,
                firstFrame: true,
              );
            },
            save: (active) async =>
                await media.save(_downloadDirectory, visible: active) != null,
          ),
        ),
      );
    } finally {
      _open = false;
    }
  }

  @override
  Widget build(BuildContext context) => InkWell(
    key: ValueKey(('matrix-photo', widget.media.item.eventId)),
    onTap: _zoom,
    child: ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 360, maxWidth: 480),
        child: Image(
          image: _provider,
          fit: BoxFit.contain,
          semanticLabel: l10nOf(context).autoMediaPhotos,
          frameBuilder: (_, child, frame, _) => frame != null
              ? child
              : const SizedBox(
                  width: 220,
                  height: 160,
                  child: Center(child: CircularProgressIndicator()),
                ),
          errorBuilder: (context, error, _) => Text(
            l10nOf(
              context,
            ).uiImageUnavailableValueB024FC(_mediaFailure(context, error)),
          ),
        ),
      ),
    ),
  );
}

/// Keep animated thumbnails, but never publish private frames in the
/// application-wide image cache. The bubble owns the stream.
class _MatrixThumbnail extends ImageProvider<_MatrixThumbnail> {
  _MatrixThumbnail(this.media, this.mounted);
  late final _stream = _ThumbnailStream(_decode());
  final MatrixRoomMedia media;
  final bool Function() mounted;

  @override
  Future<_MatrixThumbnail> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  void resolveStreamForKey(
    ImageConfiguration configuration,
    ImageStream stream,
    _MatrixThumbnail key,
    ImageErrorListener handleError,
  ) {
    if (stream.completer != null) return;
    stream.setCompleter(_stream);
  }

  Future<ui.Codec> _decode() async {
    bool active() => mounted() && media.current;
    final file = await media.photo(thumbnail: true);
    if (!active()) throw const FormatException();
    final codec = await openExternalPhotoCodec(file.path, active, edge: 640);
    if (codec == null) throw const FormatException();
    return codec;
  }
}

/// Flutter can detach a bubble while the SDK is still downloading.
class _ThumbnailStream extends MultiFrameImageStreamCompleter {
  factory _ThumbnailStream(Future<ui.Codec> task) {
    final ready = Completer<ui.Codec>.sync();
    final stream = _ThumbnailStream._(ready.future);
    unawaited(
      task.then(
        (codec) {
          if (stream._closed) {
            codec.dispose();
          } else {
            ready.complete(codec);
          }
        },
        onError: (Object error, StackTrace trace) {
          if (!stream._closed) ready.completeError(error, trace);
        },
      ),
    );
    return stream;
  }

  _ThumbnailStream._(Future<ui.Codec> codec) : super(codec: codec, scale: 1);
  bool _closed = false;

  @override
  void onDisposed() {
    _closed = true;
    super.onDisposed();
  }
}

class _MatrixDownload extends ValueNotifier<({bool busy, String? savedPath})> {
  _MatrixDownload(this.revision) : super((busy: false, savedPath: null));
  final int revision;
}

class _MatrixFile extends StatelessWidget {
  const _MatrixFile({
    required this.item,
    required this.color,
    required this.download,
    required this.onPlay,
    required this.onDownload,
  });
  final MatrixTimelineItem item;
  final Color color;
  final _MatrixDownload download;
  final VoidCallback? onPlay;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: download,
    builder: (context, state, _) => _row(context, state.busy, state.savedPath),
  );

  Widget _row(BuildContext context, bool busy, String? savedPath) {
    final size = item.sizeBytes;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onPlay != null)
          IconButton(
            key: ValueKey(('matrix-play', item.eventId)),
            tooltip: l10nOf(context).uiPlayPreview47BB44,
            onPressed: busy ? null : onPlay,
            icon: Icon(Icons.play_circle_outline, color: color),
          )
        else
          Icon(switch (item.kind) {
            MatrixItemKind.audio => Icons.audiotrack,
            MatrixItemKind.video => Icons.movie_outlined,
            _ => Icons.insert_drive_file_outlined,
          }, color: color),
        const SizedBox(width: 8),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.fileName ?? item.body,
                style: TextStyle(color: color),
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                savedPath ??
                    (size == null
                        ? l10nOf(context).uiFile2C3CAF
                        : l10nOf(context).uiValueKiBEC48AF(
                            ((size / 1024).toStringAsFixed(
                              size < 10240 ? 1 : 0,
                            )).toString(),
                          )),
                style: TextStyle(fontSize: 11, color: color),
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
        IconButton(
          tooltip: l10nOf(context).uiDownloadA479C9,
          onPressed: busy || savedPath != null ? null : onDownload,
          icon: busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(
                  savedPath != null ? Icons.check : Icons.download,
                  color: color,
                ),
        ),
      ],
    );
  }
}

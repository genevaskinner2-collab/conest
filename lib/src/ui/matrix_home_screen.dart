import 'dart:async';

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../conest_theme.dart';
import '../matrix_history_search.dart';
import '../matrix_service.dart';
import '../messenger_controller.dart';
import '../models.dart';
import 'app_mode_selector.dart';
import 'matrix_account_panel.dart';
import 'matrix_room_screen.dart';
import 'matrix_verification_requests.dart';
import 'route_visibility.dart';

/// Consume opaque Matrix taps even after expiry, so they cannot fall
/// through to an unrelated Conest conversation.
bool openMatrixNotification(
  BuildContext context,
  MessengerController controller,
  String token,
) {
  if (!token.startsWith('mx-notice-')) return false;
  final client = controller.matrixClient;
  if (client == null) return true;
  final target = client.takeNotification(token);
  if (target == null) return true;
  final item = target.currentItem;
  final timeline = client.loadedTimeline(target.roomId);
  if (item == null || timeline == null) return true;
  final anchor = MatrixHistoryMatch.loaded(timeline, item);
  if (anchor == null) return true;
  final profile = controller.appModeOwner;
  final mode = controller.appMode;
  bool current() =>
      context.mounted &&
      profile != null &&
      identical(profile, controller.appModeOwner) &&
      controller.appMode == mode &&
      (mode == AppMode.matrixOnly ||
          mode == AppMode.both && controller.showsChatNetwork('matrix')) &&
      controller.identity?.notificationsEnabled != false &&
      identical(client, controller.matrixClient) &&
      identical(item, target.currentItem);
  if (current()) {
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (context) => current()
              ? MatrixRoomScreen(
                  client: client,
                  roomId: target.roomId,
                  initialMessage: anchor,
                  palette: ConestPalette.of(context),
                )
              : Scaffold(
                  appBar: AppBar(),
                  body: Center(child: Text(l10nOf(context).xmppChatGone)),
                ),
        ),
      ),
    );
  }
  return true;
}

bool get _foreground {
  final state = WidgetsBinding.instance.lifecycleState;
  return state == null || state == AppLifecycleState.resumed;
}

bool _visible(BuildContext context) =>
    context.mounted &&
    _foreground &&
    TickerMode.valuesOf(context).enabled &&
    allContainingRoutesCurrent(context);

/// The app in Matrix-only mode: the account until signed in, then the room
/// list. Needs no Conest identity.
class MatrixHomeScreen extends StatefulWidget {
  const MatrixHomeScreen({
    super.key,
    required this.controller,
    required this.palette,
    this.notificationOpens,
  });

  final Stream<String>? notificationOpens;
  final MessengerController controller;
  final ConestPalette palette;

  @override
  State<MatrixHomeScreen> createState() => _MatrixHomeScreenState();
}

class _MatrixHomeScreenState extends State<MatrixHomeScreen> {
  late final MatrixVerificationRequests _requests;
  MatrixClientService? _shownClient;
  Object? _shownSession;
  StreamSubscription<String>? _opens;

  void _listen() {
    final owner = controller;
    _opens = widget.notificationOpens?.listen((token) {
      if (!mounted ||
          !identical(controller, owner) ||
          controller.appMode != AppMode.matrixOnly) {
        return;
      }
      openMatrixNotification(context, controller, token);
    });
  }

  MessengerController get controller => widget.controller;
  ConestPalette get palette => widget.palette;

  @override
  void initState() {
    super.initState();
    _requests = MatrixVerificationRequests(context)
      ..bind(controller.matrixClient);
    controller.addListener(_changed);
    _listen();
  }

  @override
  void didUpdateWidget(MatrixHomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, controller) ||
        !identical(oldWidget.notificationOpens, widget.notificationOpens)) {
      unawaited(_opens?.cancel());
      _listen();
    }
    if (!identical(oldWidget.controller, controller)) {
      oldWidget.controller.removeListener(_changed);
      controller.addListener(_changed);
    }
    _requests.bind(controller.matrixClient);
  }

  void _changed() {
    if (!mounted) return;
    final client = controller.matrixClient;
    _requests.bind(client);
    // The active room list listens to Matrix directly. Other controller
    // activity cannot change its previews or the signed-in controls.
    if (_shownSession != null &&
        identical(client, _shownClient) &&
        identical(client?.sessionIncarnation, _shownSession)) {
      return;
    }
    setState(() {});
  }

  @override
  void dispose() {
    controller.removeListener(_changed);
    unawaited(_opens?.cancel());
    _requests.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final client = controller.matrixClient;
    final session = client?.sessionIncarnation;
    _shownClient = client;
    _shownSession = session;
    // The room filter, scroll state and context for starting a DM belong
    // to one login. A sign-in challenge keeps the same account panel.
    return Builder(
      key: ValueKey((controller, client, session)),
      builder: (context) => _home(context, client, session),
    );
  }

  Widget _home(
    BuildContext context,
    MatrixClientService? client,
    Object? session,
  ) {
    bool current() =>
        context.mounted &&
        identical(controller.matrixClient, client) &&
        identical(client?.sessionIncarnation, session);
    return Scaffold(
      backgroundColor: palette.panel,
      appBar: AppBar(
        title: Text(l10nOf(context).uiMatrix58947E),
        actions: [
          IconButton(
            tooltip: l10nOf(context).tabSettings,
            onPressed: () {
              if (!current() || !_visible(context)) return;
              unawaited(
                Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) =>
                        _MatrixSettingsScreen(controller: controller),
                  ),
                ),
              );
            },
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      floatingActionButton: session != null && client != null
          ? FloatingActionButton(
              tooltip: l10nOf(context).uiNewMatrixChatC065C8,
              onPressed: () {
                if (current() && _visible(context)) {
                  unawaited(startMatrixChat(context, client, palette));
                }
              },
              backgroundColor: palette.primary,
              foregroundColor: palette.onPrimary,
              child: const Icon(Icons.edit_outlined),
            )
          : null,
      body: session != null && client != null
          ? ListenableBuilder(
              listenable: client,
              builder: (context, _) => _MatrixRoomList(
                client: client,
                palette: palette,
                current: current,
              ),
            )
          : client == null
          ? _unavailable(context)
          // The panel stays mounted while signing in: it holds the browser
          // sign-in's link and Cancel, and shows errors.
          : SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10nOf(context).uiSignInToYourMatrix8D0037,
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 8),
                      if (client.state == MatrixClientState.signingIn)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 12),
                          child: LinearProgressIndicator(),
                        ),
                      MatrixAccountPanel(controller: controller),
                      const SizedBox(height: 24),
                      AppModeSelector(controller: controller),
                    ],
                  ),
                ),
              ),
            ),
    );
  }

  /// Matrix-only mode in a build, or on a device, without the Matrix
  /// client: Conest stays off until the user picks it again.
  Widget _unavailable(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            l10nOf(context).uiTheMatrixClientIsNot01A5B4,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: () => controller.setAppMode(AppMode.conest),
            child: Text(l10nOf(context).uiUseConest12EEF3),
          ),
        ],
      ),
    ),
  );
}

enum _RoomView {
  all,
  unread,
  direct,
  groups,
  invitations;

  bool includes(MatrixRoom room) => switch (this) {
    all => true,
    unread => !room.invited && room.unread > 0,
    direct => !room.invited && room.direct,
    groups => !room.invited && !room.direct,
    invitations => room.invited,
  };

  String label(BuildContext context) {
    final labels = l10nOf(context);
    return switch (this) {
      all => labels.uiAllChats398E5B,
      unread => labels.telegramFilterUnread,
      direct => labels.uiDirectMessagesE7596A,
      groups => labels.uiGroupsAE9629,
      invitations => labels.uiMatrixInvitation525106,
    };
  }
}

class _MatrixRoomList extends StatefulWidget {
  const _MatrixRoomList({
    required this.client,
    required this.palette,
    required this.current,
  });

  final MatrixClientService client;
  final ConestPalette palette;
  final bool Function() current;

  @override
  State<_MatrixRoomList> createState() => _MatrixRoomListState();
}

class _MatrixRoomListState extends State<_MatrixRoomList>
    with WidgetsBindingObserver {
  List<MatrixRoom>? _ordered;
  List<MatrixRoom> _matches = const [];
  Widget? _body;
  String _query = '';
  _RoomView _view = _RoomView.all;
  Object _revision = Object();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) setState(() {});
  }

  void _filter(String query, _RoomView view) {
    if (!mounted || !widget.current() || query == _query && view == _view) {
      return;
    }
    setState(() {
      _query = query;
      _view = view;
      _ordered = null;
      _revision = Object();
    });
  }

  bool _includes(MatrixRoom room) =>
      _view.includes(room) && room.matches(_query);

  void _openRoom(String roomId, Object? incarnation, Object revision) {
    if (!mounted || !_visible(context)) return;
    final client = widget.client;
    final palette = widget.palette;
    bool current() {
      if (!mounted ||
          !widget.current() ||
          !identical(revision, _revision) ||
          incarnation == null ||
          !identical(client.roomIncarnation(roomId), incarnation)) {
        return false;
      }
      final room = client.room(roomId);
      return room != null && _includes(room);
    }

    if (!current()) return;
    // Login and room membership can change before the pushed route builds.
    bool? admitted;
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (context) => (admitted ??= current() && _visible(context))
              ? MatrixRoomScreen(
                  client: client,
                  roomId: roomId,
                  palette: palette,
                )
              : Scaffold(
                  appBar: AppBar(),
                  body: Center(child: Text(l10nOf(context).xmppChatGone)),
                ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.current()) return const SizedBox.shrink();
    if (!_visible(context)) return _body ?? const SizedBox.shrink();
    final client = widget.client;
    final ordered = client.orderedRooms;
    final revision = _revision;
    final showAll = _query.isEmpty && _view == _RoomView.all;
    void choose(_RoomView view) {
      if (mounted && identical(revision, _revision) && _visible(context)) {
        _filter(_query, view);
      }
    }

    // The service only replaces this immutable order on room refresh.
    // Live messages, edits and redactions still refresh visible previews.
    if (!identical(_ordered, ordered)) {
      _ordered = ordered;
      _matches = showAll
          ? ordered
          : [
              for (final room in ordered)
                if (_includes(room)) room,
            ];
    }
    final rooms = _matches;
    return _body = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: TextField(
            onChanged: (value) => _filter(value.trim().toLowerCase(), _view),
            decoration: InputDecoration(
              prefixIcon: _view == _RoomView.all
                  ? const Icon(Icons.search)
                  : IconButton(
                      key: const ValueKey('matrix-room-clear-filter'),
                      icon: const Icon(Icons.filter_alt_off_outlined),
                      tooltip: l10nOf(context).uiAllChats398E5B,
                      onPressed: () => choose(_RoomView.all),
                    ),
              suffixIcon: PopupMenuButton<_RoomView>(
                key: const ValueKey('matrix-room-filter'),
                tooltip: l10nOf(context).uiFilterD7DECF,
                icon: const Icon(Icons.filter_list),
                initialValue: _view,
                onSelected: choose,
                itemBuilder: (context) => [
                  for (final view in _RoomView.values)
                    CheckedPopupMenuItem(
                      key: ValueKey('matrix-room-view-${view.name}'),
                      value: view,
                      checked: _view == view,
                      child: Text(view.label(context)),
                    ),
                ],
              ),
              helperText: _view == _RoomView.all ? null : _view.label(context),
              hintText: l10nOf(context).uiSearchRoomsCCE4F9,
              isDense: true,
            ),
          ),
        ),
        Expanded(
          child: rooms.isEmpty
              ? Center(
                  child: Text(
                    showAll
                        ? l10nOf(context).uiNoMatrixChatsYet23B023
                        : l10nOf(context).uiNoRoomsFoundAD2C3E,
                  ),
                )
              : ListView.builder(
                  key: ObjectKey(revision),
                  itemCount: rooms.length,
                  itemBuilder: (context, index) {
                    final room = rooms[index];
                    // A lazy delegate can outlive a login or membership.
                    // Never pair an old title with a replacement's preview.
                    if (!mounted ||
                        !widget.current() ||
                        !identical(revision, _revision) ||
                        !identical(client.room(room.roomId), room)) {
                      return const SizedBox.shrink();
                    }
                    final incarnation = client.roomIncarnation(room.roomId);
                    final last = room.invited
                        ? null
                        : client.lastVisible(room.roomId);
                    return ListTile(
                      key: ValueKey('matrix-room-${room.roomId}'),
                      leading: CircleAvatar(
                        child: switch (room.priority) {
                          MatrixRoomPriority.favorite when !room.invited =>
                            const Icon(Icons.star, semanticLabel: 'Favorite'),
                          MatrixRoomPriority.low when !room.invited =>
                            const Icon(
                              Icons.low_priority,
                              semanticLabel: 'Low priority',
                            ),
                          _ => Icon(
                            room.direct
                                ? Icons.person_outline
                                : Icons.group_outlined,
                          ),
                        },
                      ),
                      title: Text(
                        room.invited
                            ? l10nOf(
                                context,
                              ).uiInvitationValue6F0633((room.name).toString())
                            : room.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        room.invited
                            ? l10nOf(context).uiMatrixInvitation525106
                            : last == null
                            ? (room.encrypted
                                  ? l10nOf(context).uiEncryptedChat0D7563
                                  : l10nOf(context).uiChat2CED57)
                            : matrixPreview(last),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: room.unread > 0
                          ? Badge(label: Text("${(room.unread)}"))
                          : null,
                      onTap: () =>
                          _openRoom(room.roomId, incarnation, revision),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _MatrixSettingsScreen extends StatelessWidget {
  const _MatrixSettingsScreen({required this.controller});

  final MessengerController controller;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(l10nOf(context).tabSettings)),
      body: ListenableBuilder(
        listenable: controller,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(20),
          children: [
            MatrixAccountPanel(controller: controller),
            const Divider(height: 32),
            AppModeSelector(controller: controller),
          ],
        ),
      ),
    );
  }
}

part of 'telegram_chats_screen.dart';

Widget _historyDetails(
  BuildContext context,
  TelegramClient client,
  TgMessage row,
) {
  final material = MaterialLocalizations.of(context);
  final date = row.date.toLocal();
  Widget details(String sender) => Text(
    [
      if (sender.isNotEmpty) sender,
      material.formatMediumDate(date),
      material.formatTimeOfDay(TimeOfDay.fromDateTime(date)),
    ].join(' · '),
  );
  return row.outgoing
      ? details(l10nOf(context).uiYou905CB3)
      : ValueListenableBuilder<String>(
          valueListenable: client.senderName(row.senderId),
          builder: (_, name, _) => details(name),
        );
}

class _MessageContextScreen extends StatefulWidget {
  const _MessageContextScreen({
    required this.view,
    required this.stillCurrent,
    required this.controller,
  });
  final MessengerController controller;
  final TelegramMessageContext view;
  final bool Function() stillCurrent;

  @override
  State<_MessageContextScreen> createState() => _MessageContextScreenState();
}

class _MessageContextScreenState extends State<_MessageContextScreen> {
  bool _loading = false;
  bool _failed = false;
  bool _usingMedia = false;
  int? _mediaError;
  bool? _direction;

  bool get _active => mounted && widget.stillCurrent() && widget.view.current;

  bool _visible() {
    final state = WidgetsBinding.instance.lifecycleState;
    return _active &&
        (state == null || state == AppLifecycleState.resumed) &&
        TickerMode.valuesOf(context).enabled &&
        allContainingRoutesCurrent(context);
  }

  @override
  void initState() {
    super.initState();
    widget.view.onRetired = _retired;
    if (widget.view.current) widget.view.media.addListener(_retired);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_active) unawaited(_load(null));
    });
  }

  void _retired() {
    void clear() {
      if (mounted) setState(() {});
    }

    if (WidgetsBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => clear());
    } else {
      clear();
    }
  }

  @override
  void dispose() {
    widget.view.onRetired = null;
    widget.view.media.removeListener(_retired);
    widget.view.close();
    super.dispose();
  }

  Future<void> _load(bool? towardsOlder) async {
    if (_loading || _usingMedia || !_visible()) return;
    setState(() {
      _loading = true;
      _failed = false;
      _direction = towardsOlder;
      _mediaError = null;
    });
    final ok = await widget.view.load(
      towardsOlder: towardsOlder,
      stillCurrent: _visible,
    );
    if (_active) {
      setState(() {
        _loading = false;
        _failed = !ok;
      });
    }
  }

  Future<void> _useMedia(TgMessage row, TgFile file) async {
    if (_loading || _usingMedia || !_visible()) return;
    final view = widget.view;
    final media = view.media;
    setState(() {
      _usingMedia = true;
      _mediaError = null;
    });
    final document = row.content.kind == TgContentKind.document;
    final owner = widget.controller;
    final name = row.content.file?.name;
    bool ownsSelection() =>
        _active &&
        (!document ||
            owner.telegram.ownsClient(view.client) &&
                identical(media.fileFor(row, video: false), file));
    bool active() => _visible() && ownsSelection();
    TgMessage? held;
    try {
      if (!active()) return;
      if (file.downloading) {
        final stopped = await media.stop(row, file, stillCurrent: active);
        if (!stopped && active()) setState(() => _mediaError = row.id);
        return;
      }
      if (document && file.downloaded) {
        if (name == null || !TelegramDocument.historyName(name)) return;
        final labels = l10nOf(context);
        final allowed = await showDialog<bool>(
          context: context,
          builder: (context) => ListenableBuilder(
            listenable: owner.telegram,
            builder: (context, _) => !ownsSelection()
                ? AlertDialog(title: Text(labels.uiUnavailable2C9C1F))
                : AlertDialog(
                    title: Text(labels.telegramOpenExternal),
                    content: SingleChildScrollView(child: Text(name)),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: Text(labels.actionCancel),
                      ),
                      FilledButton.icon(
                        key: const ValueKey(
                          'telegram-history-external-confirm',
                        ),
                        icon: const Icon(Icons.open_in_new),
                        onPressed: () => Navigator.pop(context, true),
                        label: Text(labels.uiOpenCF9B77),
                      ),
                    ],
                  ),
          ),
        );
        if (allowed != true || !active()) return;
      }
      final selected = held = await media.select(
        row,
        file,
        video: TelegramVideoScreen.supported,
        audio: TelegramAudio.supported,
        reserve:
            !document ||
            file.downloaded ||
            owner.identity?.connectivity.storageReserveEnabled != false,
        // A download can finish in updateFile before its request returns.
        // Selection identity is checked before dispatch inside select.
        stillCurrent: () =>
            _visible() && (!document || owner.telegram.ownsClient(view.client)),
      );
      if (!_visible()) return;
      if (selected == null) {
        setState(() => _mediaError = row.id);
        return;
      }
      final path = selected.content.file?.path;
      if (file.path == null || path == null) return;
      bool current() => _active && media.presenting(selected);
      if (!mounted || !current()) return;
      if (document) {
        bool canOpen() =>
            current() && active() && view.chat.access(selected).external;
        final ok = await _openTelegramDocument(
          owner,
          view.client,
          selected.content.file!,
          path,
          canOpen,
          history: true,
        );
        if (!ok && canOpen()) setState(() => _mediaError = row.id);
        return;
      }
      final root = view.client.filesDirectory;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          allowSnapshotting: false,
          builder: (context) => !current()
              ? _chatGone(context)
              : selected.content.kind == TgContentKind.voice ||
                    selected.content.kind == TgContentKind.audio
              ? ListenableBuilder(
                  listenable: media,
                  builder: (context, _) {
                    if (!current()) return _chatGone(context);
                    final music = selected.content.kind == TgContentKind.audio;
                    final labels = l10nOf(context);
                    return Scaffold(
                      appBar: AppBar(
                        title: Text(
                          music
                              ? labels.uiPlayPreview47BB44
                              : labels.uiPlayVoiceMessageB16684,
                        ),
                      ),
                      body: Center(
                        child: ListTile(
                          title: Text(telegramPreview(context, selected)),
                          trailing: allContainingRoutesCurrent(context)
                              ? TelegramVoicePlayButton(
                                  path: path,
                                  root: root,
                                  music: music,
                                  opened: () => media.presented(selected),
                                  service: () =>
                                      widget.controller.voiceMessageService,
                                  current: () =>
                                      current() &&
                                      context.mounted &&
                                      allContainingRoutesCurrent(context),
                                )
                              : null,
                        ),
                      ),
                    );
                  },
                )
              : selected.content.isVideo
              ? TelegramVideoScreen(
                  session: media,
                  current: current,
                  prepare: (active) =>
                      TelegramVideoScreen.prepareLocal(root, path, active),
                  circular: selected.content.kind == TgContentKind.videoNote,
                  presented: () => media.presented(selected),
                )
              : TelegramPhotoScreen(
                  root: root,
                  path: path,
                  current: current,
                  session: media,
                  presented: () => media.presented(selected),
                ),
        ),
      );
    } finally {
      if (held != null) media.release(held);
      if (mounted) setState(() => _usingMedia = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    if (!_active) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(l10n.uiUnavailable2C9C1F)),
      );
    }
    final view = widget.view;
    final rows = view.rows;
    final focus = view.focus;

    Widget tile(int index) {
      final row = rows[index];
      final file = view.media.fileFor(
        row,
        video: TelegramVideoScreen.supported,
        audio: TelegramAudio.supported,
      );
      return ListTile(
        key: ValueKey('telegram-context-${row.id}'),
        selected: index == focus,
        selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
        title: Text(telegramPreview(context, row)),
        subtitle: _mediaError == row.id
            ? Text(l10n.uiUnavailable2C9C1F)
            : _historyDetails(context, view.client, row),
        trailing: file == null
            ? null
            : IconButton(
                key: ValueKey('telegram-context-file-${row.id}'),
                tooltip: file.downloading
                    ? l10n.telegramStopDownload
                    : file.downloaded
                    ? l10n.uiOpenCF9B77
                    : l10n.telegramDownload,
                icon: Icon(
                  file.downloading
                      ? Icons.stop_circle_outlined
                      : !file.downloaded
                      ? Icons.download_outlined
                      : row.content.kind == TgContentKind.document
                      ? Icons.open_in_new
                      : row.content.kind == TgContentKind.photo
                      ? Icons.photo_outlined
                      : Icons.play_circle_outline,
                ),
                onPressed: _loading || _usingMedia
                    ? null
                    : () => _useMedia(row, file),
              ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(telegramChatTitle(context, view.chat)),
        actions: [
          IconButton(
            key: const ValueKey('telegram-context-older'),
            tooltip: l10n.telegramOlderContext,
            icon: const Icon(Icons.arrow_upward),
            onPressed: view.older && !_loading && !_usingMedia
                ? () => _load(true)
                : null,
          ),
          IconButton(
            key: const ValueKey('telegram-context-newer'),
            tooltip: l10n.telegramNewerContext,
            icon: const Icon(Icons.arrow_downward),
            onPressed: view.newer && !_loading && !_usingMedia
                ? () => _load(false)
                : null,
          ),
        ],
      ),
      body: Column(
        children: [
          // Keep the action locked, but do not animate underneath a
          // document confirmation or another covering route.
          if ((_loading || _usingMedia) && allContainingRoutesCurrent(context))
            const LinearProgressIndicator()
          else if (_failed && view.missingDate)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(l10n.telegramEmptyDate),
            )
          else if (_failed)
            TextButton(
              key: const ValueKey('telegram-context-retry'),
              onPressed: () => _load(_direction),
              child: Text(l10n.uiRetry9F5CD8),
            ),
          if (rows.isNotEmpty)
            Expanded(
              child: CustomScrollView(
                key: ObjectKey(rows),
                center: const ValueKey('telegram-context-center'),
                anchor: 0.4,
                slivers: [
                  SliverList.builder(
                    itemCount: rows.length - 1 - focus,
                    itemBuilder: (_, i) => tile(focus + 1 + i),
                  ),
                  SliverList.builder(
                    key: const ValueKey('telegram-context-center'),
                    itemCount: focus + 1,
                    itemBuilder: (_, i) => tile(focus - i),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

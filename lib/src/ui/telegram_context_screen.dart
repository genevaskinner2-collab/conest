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
  const _MessageContextScreen({required this.view, required this.stillCurrent});
  final TelegramMessageContext view;
  final bool Function() stillCurrent;

  @override
  State<_MessageContextScreen> createState() => _MessageContextScreenState();
}

class _MessageContextScreenState extends State<_MessageContextScreen> {
  bool _loading = false;
  bool _failed = false;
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
    widget.view.close();
    super.dispose();
  }

  Future<void> _load(bool? towardsOlder) async {
    if (_loading || !_visible()) return;
    setState(() {
      _loading = true;
      _failed = false;
      _direction = towardsOlder;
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
      return ListTile(
        key: ValueKey('telegram-context-${row.id}'),
        selected: index == focus,
        selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
        title: Text(telegramPreview(context, row)),
        subtitle: _historyDetails(context, view.client, row),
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
            onPressed: view.older && !_loading ? () => _load(true) : null,
          ),
          IconButton(
            key: const ValueKey('telegram-context-newer'),
            tooltip: l10n.telegramNewerContext,
            icon: const Icon(Icons.arrow_downward),
            onPressed: view.newer && !_loading ? () => _load(false) : null,
          ),
        ],
      ),
      body: Column(
        children: [
          if (_loading)
            const LinearProgressIndicator()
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

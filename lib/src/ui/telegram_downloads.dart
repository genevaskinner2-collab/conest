part of 'telegram_chats_screen.dart';

/// TDLib controls one transfer per file ID, even if several chats use it.
/// This view only observes live file updates. It never opens a conversation.
final class _TelegramDownloadsScreen extends StatefulWidget {
  const _TelegramDownloadsScreen({required this.client, required this.current});

  final TelegramClient client;
  final bool Function() current;

  @override
  State<_TelegramDownloadsScreen> createState() =>
      _TelegramDownloadsScreenState();
}

class _TelegramDownloadsScreenState extends State<_TelegramDownloadsScreen>
    with WidgetsBindingObserver {
  TgFile? _failed;
  bool _ticking = true;

  bool get _foreground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  @override
  void initState() {
    super.initState();
    widget.client.addListener(_changed);
    widget.client.downloadStops.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.client.removeListener(_changed);
    widget.client.downloadStops.removeListener(_changed);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _changed();
  }

  void _changed() {
    if (mounted && (!widget.current() || _ticking && _foreground)) {
      setState(() {});
    }
  }

  Future<void> _stop(TgFile file) async {
    bool current() =>
        mounted &&
        widget.current() &&
        _foreground &&
        _ticking &&
        allContainingRoutesCurrent(context) &&
        identical(widget.client.files[file.id], file) &&
        file.downloading &&
        !file.downloaded;
    if (!current() || widget.client.stoppingDownload(file.id)) return;
    if (identical(file, _failed)) setState(() => _failed = null);
    try {
      await widget.client.cancelDownload(file);
    } catch (_) {
      // TDLib diagnostics can include private local paths.
      if (current()) setState(() => _failed = file);
    }
  }

  Widget _row(BuildContext context, TgFile file) {
    final labels = l10nOf(context);
    final theme = Theme.of(context);
    final known = file.size > 0;
    final received = file.downloadedBytes < 0
        ? 0
        : known && file.downloadedBytes > file.size
        ? file.size
        : file.downloadedBytes;
    final bytes = MessageInfoDialog.sizeLabel(received);
    final name =
        widget.client.downloadName(file) ??
        '${labels.uiFile2C3CAF} #${file.id}';
    return Padding(
      key: ValueKey('telegram-download-${file.id}'),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 6),
          if (known) ...[
            LinearProgressIndicator(value: received / file.size),
            const SizedBox(height: 6),
          ],
          Text(
            known
                ? '$bytes / ${MessageInfoDialog.sizeLabel(file.size)}'
                : bytes,
            textDirection: TextDirection.ltr,
            style: theme.textTheme.bodySmall,
          ),
          if (identical(file, _failed))
            Text(
              labels.uiUnavailable2C9C1F,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          TextButton.icon(
            key: ValueKey('telegram-download-stop-${file.id}'),
            onPressed:
                widget.client.stoppingDownload(file.id) || file.downloaded
                ? null
                : () => _stop(file),
            icon: const Icon(Icons.stop_circle_outlined),
            label: Text(labels.telegramStopDownload),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.current()) return const SizedBox.shrink();
    _ticking = TickerMode.valuesOf(context).enabled;
    final labels = l10nOf(context);
    final transfers = widget.client.activeDownloads;
    return Scaffold(
      key: const ValueKey('telegram-downloads-screen'),
      appBar: AppBar(title: Text(labels.telegramDownloads)),
      body: transfers.isEmpty
          ? Center(child: Text(labels.uiNoTransfersYetB8E5C1))
          : SafeArea(
              child: ListView.separated(
                itemCount: transfers.length,
                itemBuilder: (context, index) =>
                    _row(context, transfers[index]),
                separatorBuilder: (_, _) => const Divider(height: 1),
              ),
            ),
    );
  }
}

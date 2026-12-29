part of 'discord_directory_screen.dart';

class _ExportScreen extends StatefulWidget {
  const _ExportScreen({
    super.key,
    required this.account,
    required this.owner,
    required this.current,
    required this.close,
  });
  final DiscordAccount account;
  final Object owner;
  final bool Function() current;
  final VoidCallback close;
  @override
  State<_ExportScreen> createState() => _ExportScreenState();
}

class _ExportScreenState extends State<_ExportScreen> {
  final _query = TextEditingController();
  String _submitted = '';
  final _starts = <String?>[null];
  DiscordExport? _export;
  bool _busy = false;
  DiscordExportError? _error;
  bool get _active => mounted && widget.current();
  bool get _visible =>
      _active &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  @override
  void dispose() {
    _query.dispose();
    _export?.close();
    super.dispose();
  }

  Future<void> _select() async {
    if (!_visible || _busy) return;
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      final path = await FilePicker.getDirectoryPath(
        dialogTitle: 'Choose an extracted Discord data package',
      );
      if (path == null ||
          !mounted ||
          !widget.current() ||
          !allContainingRoutesCurrent(context)) {
        return;
      }
      final chosen = DiscordExport(widget.account, widget.owner, path);
      _export?.close();
      _export = chosen;
      _query.clear();
      _submitted = '';
      _starts.length = 1;
      await chosen.read();
    } on DiscordExportError catch (error) {
      _error = error;
      _export?.close();
      _export = null;
    } catch (_) {
      _error = DiscordExportError.unavailable;
    } finally {
      if (_active) setState(() => _busy = false);
    }
  }

  Future<void> _show(DiscordExportRow? channel, {int step = 0}) async {
    final export = _export;
    if (!_visible || export == null || !export.current || _busy) return;
    if (step > 0) {
      final next = export.next;
      if (next == null) return;
      _starts.add(next);
    } else if (step < 0) {
      if (_starts.length == 1) return;
      _starts.removeLast();
    } else {
      if (!identical(channel, export.channel)) _query.clear();
      _submitted = _query.text.trim();
      _starts.length = 1;
    }
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      await export.read(
        channel: channel,
        query: _submitted,
        before: _starts.last,
      );
    } on DiscordExportError catch (error) {
      _error = error;
    } finally {
      if (_active && identical(export, _export)) setState(() => _busy = false);
    }
  }

  void _back() {
    if (!_visible) return;
    if (_busy || _export?.channel == null) {
      widget.close();
    } else {
      _show(null);
    }
  }

  Widget _failure(DiscordExportError error) => Text(switch (error) {
    DiscordExportError.account =>
      'This package belongs to another Discord account.',
    DiscordExportError.large =>
      'One file or the search is too large. Limits are 8 MiB for account data, 4 MiB for the index and 32 MiB for a conversation.',
    DiscordExportError.format =>
      'This folder does not contain a supported Discord JSON export.',
    DiscordExportError.unavailable =>
      'Could not open this folder. Choose a local extracted folder accessible to Conest.',
  }, style: TextStyle(color: Theme.of(context).colorScheme.error));

  Widget _header(DiscordExport? data, DiscordExportRow? channel) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(
        'Local export · Only messages you sent. This history does not update with Discord.',
      ),
      if (data == null) ...[
        const SizedBox(height: 16),
        const Text(
          'Choose the unzipped data package containing the Account and Messages folders. Conest checks the account ID and reads the message index and conversations you open.',
        ),
        const SizedBox(height: 8),
        const Text(
          'Nothing is uploaded or saved in Conest. Attachment links stay closed.',
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const ValueKey('discord-export-folder'),
          onPressed: _busy ? null : _select,
          icon: const Icon(Icons.folder_open),
          label: const Text('Choose extracted folder'),
        ),
      ] else ...[
        if (channel != null)
          Text(
            channel.text.isEmpty ? 'Channel ${channel.id}' : channel.text,
            style: Theme.of(context).textTheme.titleMedium,
          ),
        TextField(
          key: const ValueKey('discord-export-search'),
          controller: _query,
          textInputAction: TextInputAction.search,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            hintText: channel == null
                ? 'Search exported channels'
                : 'Search my exported messages',
            suffixIcon: IconButton(
              tooltip: 'Search export',
              icon: const Icon(Icons.search),
              onPressed: _busy ? null : () => _show(channel),
            ),
          ),
          onSubmitted: (_) => _show(channel),
        ),
        if (!_busy && (_starts.length > 1 || data.next != null))
          Row(
            children: [
              IconButton(
                tooltip: 'Previous page',
                onPressed: _starts.length <= 1
                    ? null
                    : () => _show(channel, step: -1),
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
                onPressed: data.next == null
                    ? null
                    : () => _show(channel, step: 1),
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
        if (!_busy && _error == null && data.rows.isEmpty)
          const Text('No matching entries in this export.'),
      ],
      if (_error case final problem?) _failure(problem),
      if (_busy) const LinearProgressIndicator(),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final data = _export;
    final channel = data?.channel;
    final rows = data?.rows ?? const <DiscordExportRow>[];
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, result) {
        if (!popped) _back();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Exported messages'),
          leading: BackButton(onPressed: _back),
          actions: [
            if (data != null)
              IconButton(
                icon: const Icon(Icons.close),
                tooltip: 'Close export',
                onPressed: widget.close,
              ),
          ],
        ),
        body: SafeArea(
          child: ListView.builder(
            key: ValueKey((channel?.id, _submitted, _starts.last)),
            padding: const EdgeInsets.all(16),
            itemCount: rows.length + 1,
            itemBuilder: (context, index) {
              if (index == 0) return _header(data, channel);
              final row = rows[index - 1];
              final body = row.truncated ? '${row.text}…' : row.text;
              if (channel == null) {
                return ListTile(
                  key: ValueKey('discord-export-channel-${row.id}'),
                  title: Text(body.isEmpty ? 'Channel ${row.id}' : body),
                  subtitle: Text(row.id),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    if (identical(rows, data?.rows)) _show(row);
                  },
                );
              }
              final local = row.sent.toLocal();
              final labels = MaterialLocalizations.of(context);
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${labels.formatShortDate(local)} · ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(local))}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (body.isNotEmpty) Text(body),
                    if (row.attached) const Text('Attachment listed in export'),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

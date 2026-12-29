part of 'discord_directory_screen.dart';

class _OfflineActions extends StatelessWidget {
  const _OfflineActions({
    required this.controller,
    required this.account,
    required this.owner,
    required this.saved,
    required this.visible,
    this.directory,
  });

  final MessengerController controller;
  final DiscordAccount account;
  final Object owner;
  final DiscordSavedLogin saved;
  final DiscordDirectory? directory;
  final bool Function() visible;

  bool get _current =>
      identical(controller.discord.oauth, account) &&
      identical(account.selection, owner) &&
      (directory == null || identical(directory, account.directory)) &&
      (identical(saved, account.savedLogin) ||
          controller.discord.accounts.saved.contains(saved));

  void _edit(DiscordDirectory? active) {
    if (!_current || !visible() || account.busy) return;
    account.saveServers(owner, saved, directory: active);
  }

  void _view(BuildContext context, {bool compare = false}) {
    if (!_current || !visible() || account.busy) return;
    var copy = saved.openServers();
    List<DiscordServerChange>? changes;
    if (compare) {
      final active = directory;
      if (active == null || !DiscordDirectory.features.changes) return;
      try {
        changes = copy?.changes(saved.userId, active);
      } on FormatException {
        copy = null;
      }
    }
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _OfflineServers(
          controller: controller,
          copy: copy,
          changes: changes,
          username: saved.username,
          current: () => _current,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (directory != null)
        Text(
          DiscordDirectory.features.favorites
              ? 'Save server names, IDs and favorites in this profile. Update the copy to keep new favorites after restart.'
              : 'An offline copy saves server names and IDs in this profile. Update it here when the list changes.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      Wrap(
        spacing: 8,
        children: [
          if (directory != null)
            TextButton.icon(
              key: const ValueKey('discord-save-servers'),
              onPressed: account.busy ? null : () => _edit(directory),
              icon: const Icon(Icons.download_outlined),
              label: Text(
                saved.hasServers ? 'Update offline list' : 'Save list offline',
              ),
            ),
          if (saved.hasServers) ...[
            if (directory != null && DiscordDirectory.features.changes)
              TextButton(
                key: const ValueKey('discord-compare-servers'),
                onPressed: account.busy
                    ? null
                    : () => _view(context, compare: true),
                child: const Text('Changes since saving'),
              ),
            TextButton(
              key: ValueKey('discord-saved-servers-${saved.userId}'),
              onPressed: account.busy ? null : () => _view(context),
              child: const Text('View offline list'),
            ),
            TextButton(
              key: ValueKey('discord-remove-servers-${saved.userId}'),
              onPressed: account.busy ? null : () => _edit(null),
              child: const Text('Remove offline list'),
            ),
          ],
        ],
      ),
    ],
  );
}

class _OfflineServers extends StatefulWidget {
  const _OfflineServers({
    required this.controller,
    required this.copy,
    required this.changes,
    required this.username,
    required this.current,
  });
  final MessengerController controller;
  final DiscordOfflineDirectory? copy;
  final List<DiscordServerChange>? changes;
  final String username;
  final bool Function() current;
  @override
  State<_OfflineServers> createState() => _OfflineServersState();
}

class _OfflineServersState extends State<_OfflineServers> {
  String _query = '';

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final copy = widget.copy;
      if (!widget.current() || copy == null) {
        return Scaffold(
          appBar: AppBar(),
          body: const Center(child: Text('This offline list is unavailable.')),
        );
      }
      final changes = widget.changes;
      bool matches(DiscordServerName? row) =>
          row != null &&
          (row.name.toLowerCase().contains(_query) || row.id == _query);
      final rows = <DiscordServerChange>[
        if (changes == null)
          for (final row in copy.ordered)
            if (matches(row)) (previous: row, current: null),
        if (changes != null)
          for (final change in changes)
            if (matches(change.current) || matches(change.previous)) change,
      ];
      final saved = copy.savedAt.toLocal();
      final date = MaterialLocalizations.of(context);
      return Scaffold(
        appBar: AppBar(
          title: Text(changes == null ? 'Offline servers' : 'Server changes'),
        ),
        body: SafeArea(
          child: ListView.builder(
            itemCount: rows.isEmpty ? 2 : rows.length + 1,
            padding: const EdgeInsets.all(16),
            itemBuilder: (context, index) {
              if (index == 0) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '@${widget.username} · Saved ${date.formatMediumDate(saved)} ${date.formatTimeOfDay(TimeOfDay.fromDateTime(saved))}',
                    ),
                    if (changes != null)
                      const Text(
                        'Compared with your last refresh. Missing servers may reappear.',
                      ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const ValueKey('discord-offline-search'),
                      enableSuggestions: false,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: 'Find a server by name or ID',
                        prefixIcon: Icon(Icons.search),
                      ),
                      onChanged: (s) =>
                          setState(() => _query = s.trim().toLowerCase()),
                    ),
                  ],
                );
              }
              if (rows.isEmpty) {
                return Padding(
                  padding: const EdgeInsets.only(top: 24),
                  child: Text(
                    changes == null
                        ? 'No saved servers match.'
                        : changes.isEmpty
                        ? 'Your server list has not changed.'
                        : 'No changes match.',
                  ),
                );
              }
              final change = rows[index - 1];
              final row = change.current ?? change.previous!;
              return ListTile(
                key: ValueKey(row.id),
                contentPadding: EdgeInsets.zero,
                leading: changes == null && copy.isFavorite(row.id)
                    ? const Icon(Icons.star, semanticLabel: 'Favorite')
                    : null,
                title: Text(row.name),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (changes != null)
                      Text(
                        change.previous == null
                            ? 'Newly listed'
                            : change.current == null
                            ? 'No longer listed'
                            : 'Renamed from ${change.previous!.name}',
                      ),
                    SelectableText(row.id),
                  ],
                ),
              );
            },
          ),
        ),
      );
    },
  );
}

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
      (identical(saved, account.savedLogin) ||
          controller.discord.accounts.saved.contains(saved));

  void _edit(DiscordDirectory? active) {
    if (!_current || !visible() || account.busy) return;
    account.saveServers(owner, saved, directory: active);
  }

  void _view(BuildContext context) {
    if (!_current || !visible() || account.busy) return;
    final copy = saved.openServers();
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _OfflineServers(
          controller: controller,
          copy: copy,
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
          'An offline copy saves server names and IDs in this profile. Update it here when the list changes.',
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
    required this.username,
    required this.current,
  });
  final MessengerController controller;
  final DiscordOfflineDirectory? copy;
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
      final rows = copy.servers
          .where(
            (row) =>
                row.name.toLowerCase().contains(_query) || row.id == _query,
          )
          .toList(growable: false);
      final saved = copy.savedAt.toLocal();
      final date = MaterialLocalizations.of(context);
      return Scaffold(
        appBar: AppBar(title: const Text('Offline servers')),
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
                return const Padding(
                  padding: EdgeInsets.only(top: 24),
                  child: Text('No saved servers match.'),
                );
              }
              final row = rows[index - 1];
              return ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(row.name),
                subtitle: SelectableText(row.id),
              );
            },
          ),
        ),
      );
    },
  );
}

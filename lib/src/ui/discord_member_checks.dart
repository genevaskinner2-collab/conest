part of 'discord_directory_screen.dart';

/// Read only server checks already in memory. Opening a result never
/// fetches or refreshes a membership on its own.
class _MemberChecks extends StatefulWidget {
  const _MemberChecks({
    required this.account,
    required this.directory,
    required this.owner,
    required this.open,
  });

  final DiscordAccount account;
  final DiscordDirectory directory;
  final Object owner;
  final void Function(DiscordGuild guild, DiscordMembership membership) open;

  @override
  State<_MemberChecks> createState() => _MemberChecksState();
}

class _MemberChecksState extends State<_MemberChecks> {
  Timer? _timer;
  String _query = '';
  late final _servers = {
    for (final guild in widget.directory.guilds) guild.id: guild,
  };
  List<DiscordMembership> _rows = const [];

  @override
  void initState() {
    super.initState();
    _read();
  }

  @override
  void didUpdateWidget(_MemberChecks oldWidget) {
    super.didUpdateWidget(oldWidget);
    _read();
  }

  void _read() {
    _timer?.cancel();
    final page = widget.account.checkedMemberships(
      widget.owner,
      widget.directory,
    );
    _rows = page?.entries ?? const [];
    if (page != null && _rows.isNotEmpty) {
      _timer = Timer(page.validFor + const Duration(milliseconds: 1), () {
        if (mounted) setState(_read);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final results = [
      for (final entry in _rows)
        if (_servers[entry.guildId] case final guild?
            when guild.matches(_query) ||
                entry.nickname?.toLowerCase().contains(_query) == true)
          (guild, entry),
    ];
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: results.isEmpty ? 2 : results.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Checks stay here for up to two minutes. Open a server to review your membership.',
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('discord-check-search'),
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'Server, ID or nickname',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: (query) =>
                    setState(() => _query = query.trim().toLowerCase()),
              ),
            ],
          );
        }
        if (results.isEmpty) {
          return Padding(
            padding: const EdgeInsets.only(top: 24),
            child: Text(
              _rows.isEmpty ? 'No recent memberships.' : 'No matches.',
            ),
          );
        }
        final (guild, entry) = results[index - 1];
        final time = MaterialLocalizations.of(
          context,
        ).formatTimeOfDay(TimeOfDay.fromDateTime(entry.checkedAt.toLocal()));
        return ListTile(
          key: ValueKey('discord-check-${guild.id}'),
          title: Text(guild.name),
          subtitle: Text(
            [
              ?entry.nickname,
              if (entry.pending) 'Screening pending',
              if (entry.boosting != null) 'Boosting',
              'Checked at $time',
            ].join(' · '),
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: widget.account.busy ? null : () => widget.open(guild, entry),
        );
      },
    );
  }
}

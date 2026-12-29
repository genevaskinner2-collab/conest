part of 'discord_directory_screen.dart';

/// The pasted code lives only in this view. A preview is short-lived,
/// and opening the official link is a separate, explicit decision.
class _InviteScreen extends StatefulWidget {
  const _InviteScreen({
    super.key,
    required this.account,
    required this.owner,
    required this.directory,
    required this.visible,
    required this.open,
    required this.close,
  });

  final DiscordAccount account;
  final Object owner;
  final DiscordDirectory directory;
  final bool Function() visible;
  final Future<void> Function(Uri) open;
  final VoidCallback close;

  @override
  State<_InviteScreen> createState() => _InviteScreenState();
}

class _InviteScreenState extends State<_InviteScreen> {
  final _input = TextEditingController();
  Timer? _timer;
  DiscordServerInvite? _preview;
  String? _error;
  bool _pending = false;

  Duration? get _remaining =>
      widget.account.inviteWindow(widget.owner, widget.directory);

  @override
  void dispose() {
    _timer?.cancel();
    _input.dispose();
    super.dispose();
  }

  void _reset([String? error]) {
    _timer?.cancel();
    _preview = null;
    _error = error;
  }

  Future<void> _review() async {
    if (!mounted) return;
    final account = widget.account;
    if (!widget.visible() ||
        _pending ||
        _preview != null ||
        account.busy ||
        account.retryAt != null) {
      return;
    }
    final link = DiscordInviteLink.parse(_input.text);
    if (link == null) {
      setState(
        () => _error =
            'Enter a plain discord.gg link, discord.com/invite link or invite code.',
      );
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _error = null;
      _pending = true;
      _input.clear();
    });
    final result = await account.reviewInvite(
      widget.owner,
      widget.directory,
      link,
    );
    if (!mounted) return;
    final visible = widget.visible();
    setState(() {
      _pending = false;
      if (!visible) return;
      final remaining = _remaining;
      if (remaining == null) {
        _error = 'Refresh your Discord server list to check an invite.';
        return;
      }
      if (result == null) {
        if (account.retryAt != null) return;
        _error = account.error == null
            ? 'Could not verify this server invite. It may have expired or be for another kind of invitation.'
            : _errorText(account.error!);
        return;
      }
      var window = const Duration(minutes: 2);
      if (remaining < window) window = remaining;
      if (result.expires case final expires?) {
        final left = expires.difference(DateTime.now());
        if (left <= Duration.zero) {
          _error = 'This invite has expired.';
          return;
        }
        if (left < window) window = left;
      }
      _preview = result;
      _timer = Timer(window, () {
        if (mounted) {
          setState(() => _reset('Preview expired. Check the invite again.'));
        }
      });
    });
  }

  Future<void> _open(DiscordServerInvite invite) async {
    if (!mounted ||
        !widget.visible() ||
        !identical(invite, _preview) ||
        _pending ||
        widget.account.busy) {
      return;
    }
    if (_remaining == null ||
        _timer?.isActive != true ||
        invite.expires?.isAfter(DateTime.now()) == false) {
      setState(() => _reset('Preview expired. Check the invite again.'));
      return;
    }
    setState(() => _pending = true);
    var failed = false;
    try {
      await widget.open(invite.link.external);
    } catch (_) {
      failed = true;
    }
    if (mounted) {
      setState(() {
        _pending = false;
        if (identical(invite, _preview)) {
          if (failed) {
            _error = 'Could not open Discord.';
          } else {
            _reset();
          }
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.directory;
    final busy = widget.account.busy || _pending;
    final retry = widget.account.retryAt;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) widget.close();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Review a server invite'),
          leading: BackButton(onPressed: widget.close),
        ),
        body: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            Text(
              '@${data.username}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            if (_preview case final invite?) ...[
              Text(
                invite.guildName,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              Text('Server ID · ${invite.guildId}'),
              if (invite.channel case final channel?)
                Text('Channel · $channel'),
              if (invite.members case final members?)
                Text('About $members members'),
              if (invite.online case final online?)
                Text('About $online online'),
              if (invite.guest)
                const Text('Guest access to a voice channel only.'),
              if (invite.expires case final expires?)
                Text('Expires · ${expires.toLocal()}'),
              if (data.guilds.any((guild) => guild.id == invite.guildId))
                const Text('Already in your Discord server list.'),
              const SizedBox(height: 16),
              const Text(
                'Discord will use the account signed in there. Check the account and server before accepting.',
              ),
              const SizedBox(height: 8),
              FilledButton(
                key: const ValueKey('discord-invite-open'),
                onPressed: busy ? null : () => _open(invite),
                child: const Text('Open in Discord'),
              ),
              TextButton(
                onPressed: busy ? null : () => setState(_reset),
                child: const Text('Check another invite'),
              ),
            ] else ...[
              const Text(
                'Checking sends the invite code to Discord without your login. Conest never joins a server for you.',
              ),
              const SizedBox(height: 16),
              TextField(
                key: const ValueKey('discord-invite-input'),
                controller: _input,
                enabled: !busy,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                autofillHints: null,
                autocorrect: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Server invite link or code',
                ),
              ),
              const SizedBox(height: 12),
              FilledButton(
                key: const ValueKey('discord-invite-review'),
                onPressed: busy || retry != null ? null : _review,
                child: Text(_pending ? 'Checking…' : 'Check invite'),
              ),
            ],
            if (retry != null)
              Text(_waitText(context, retry))
            else if (_error case final message?)
              Text(message),
          ],
        ),
      ),
    );
  }
}

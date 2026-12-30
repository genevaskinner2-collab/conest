part of 'discord_directory_screen.dart';

/// Consent and composing are separate steps. Never open a browser from
/// build, restore a draft into another channel, or retry a write on resume.
class _PostingScreen extends StatefulWidget {
  const _PostingScreen({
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
  final DiscordBrowser open;
  final VoidCallback close;

  @override
  State<_PostingScreen> createState() => _PostingScreenState();
}

class _PostingScreenState extends State<_PostingScreen> {
  Object? _choice;
  bool _removed = false;

  bool get _ready =>
      mounted &&
      widget.visible() &&
      !widget.account.busy &&
      widget.account.retryAt == null;

  @override
  void dispose() {
    if (_choice case final choice?) widget.account.cancelChannelChoice(choice);
    super.dispose();
  }

  Future<void> _choose() async {
    if (!_ready || _choice != null || widget.account.postTarget != null) return;
    final choice = Object();
    setState(() {
      _choice = choice;
      _removed = false;
    });
    try {
      await widget.account.chooseChannel(
        widget.owner,
        widget.directory,
        choice,
        (url) async {
          if (!mounted || !widget.visible() || !identical(choice, _choice)) {
            throw DiscordSignInError.cancelled;
          }
          await widget.open(url);
        },
      );
    } finally {
      if (mounted && identical(choice, _choice)) setState(() => _choice = null);
    }
  }

  String _issue(DiscordPostingError error) => switch (error) {
    DiscordPostingError.consent =>
      'Could not verify the account and channel. If Discord created a webhook, review it in Server Settings under Integrations.',
    DiscordPostingError.changed =>
      'This webhook changed or is no longer available. Review it in Discord before choosing a channel again.',
    DiscordPostingError.member =>
      'Discord could not confirm your server membership. Refresh your server list before trying again.',
    DiscordPostingError.text => 'Enter a message of up to 2,000 characters.',
    DiscordPostingError.inspection =>
      'Could not verify the channel. No changes were sent.',
    DiscordPostingError.postChanged =>
      'That post changed or is no longer available. Review it in Discord.',
    DiscordPostingError.unconfirmed =>
      'Discord did not confirm the change. Check the channel in Discord before trying again.',
    DiscordPostingError.refresh =>
      'Return to your server list and refresh it to continue.',
  };

  @override
  Widget build(BuildContext context) {
    final account = widget.account;
    final target = account.postTarget;
    final server = target?.server(widget.directory);
    final waiting = account.retryAt;
    final busy = account.busy || _choice != null;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) widget.close();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Channel post'),
          leading: BackButton(onPressed: widget.close),
        ),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '@${widget.directory.username}',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                if (busy) const LinearProgressIndicator(),
                if (waiting != null)
                  Text(_waitText(context, waiting))
                else if (account.postingError case final error?)
                  Text(_issue(error))
                else if (account.error case final error?)
                  Text(_errorText(error)),
                if (target == null || server == null) ...[
                  if (_removed) const Text('Webhook removed from Discord.'),
                  const Text(
                    'Choose a server and text channel in Discord. Approving creates a webhook in that channel. You need permission to manage webhooks.',
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Posts appear under the webhook name. Personal DMs and channel history stay in Discord.',
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Conest keeps access for this session. The webhook stays on the server until removed here or in Discord under Server Settings → Integrations.',
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    key: const ValueKey('discord-channel-choose'),
                    onPressed: busy || waiting != null ? null : _choose,
                    icon: const Icon(Icons.open_in_browser),
                    label: const Text('Choose channel in Discord'),
                  ),
                  if (_choice case final choice?)
                    TextButton(
                      key: const ValueKey('discord-channel-cancel'),
                      onPressed: () {
                        if (mounted &&
                            widget.visible() &&
                            identical(_choice, choice)) {
                          account.cancelChannelChoice(choice);
                        }
                      },
                      child: Text(l10nOf(context).actionCancel),
                    ),
                ] else ...[
                  Text(
                    server.name,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  Text(
                    'Channel ID · ${target.channel}',
                    textDirection: TextDirection.ltr,
                  ),
                  Text('Posting as webhook · ${target.name}'),
                  const SizedBox(height: 8),
                  const Text(
                    'Channel members can see your post. Mentions are silent and link previews are off.',
                  ),
                  const SizedBox(height: 16),
                  _ChannelComposer(
                    key: ObjectKey(target),
                    screen: widget,
                    target: target,
                    removed: () {
                      if (mounted) setState(() => _removed = true);
                    },
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ChannelComposer extends StatefulWidget {
  const _ChannelComposer({
    super.key,
    required this.screen,
    required this.target,
    required this.removed,
  });
  final _PostingScreen screen;
  final DiscordPostTarget target;
  final VoidCallback removed;

  @override
  State<_ChannelComposer> createState() => _ChannelComposerState();
}

final class _PostReview {
  _PostReview(this.post, this.delete);
  final DiscordPostReceipt post;
  final bool delete;
}

class _ChannelComposerState extends State<_ChannelComposer> {
  final _draft = TextEditingController();
  final _editor = TextEditingController();
  _PostReview? _review;
  String? _receipt;
  String? _change;
  Object? _confirmation;
  bool _pending = false;
  bool get _ready =>
      mounted &&
      !_pending &&
      widget.screen.visible() &&
      identical(widget.screen.account.postTarget, widget.target) &&
      !widget.screen.account.busy &&
      widget.screen.account.retryAt == null;

  @override
  void dispose() {
    _draft.dispose();
    _editor.dispose();
    super.dispose();
  }

  Future<void> _send(String text) async {
    if (!_ready ||
        _review != null ||
        _confirmation != null ||
        text != _draft.text ||
        text.trim().isEmpty ||
        text.length > 2000) {
      return;
    }
    final screen = widget.screen;
    setState(() {
      _receipt = null;
      _change = null;
      _pending = true;
    });
    final result = await screen.account.sendChannelText(
      screen.owner,
      screen.directory,
      widget.target,
      text,
    );
    if (!mounted) return;
    setState(() {
      _pending = false;
      if (result == null ||
          !identical(screen.account.postTarget, widget.target)) {
        return;
      }
      _receipt = result;
      if (_draft.text == text) _draft.clear();
    });
  }

  Future<void> _remove(Object confirmation) async {
    if (!_ready || _review != null || !identical(_confirmation, confirmation)) {
      return;
    }
    final screen = widget.screen;
    final removed = widget.removed;
    setState(() {
      _pending = true;
      _confirmation = null;
    });
    final result = await screen.account.removeChannel(
      screen.owner,
      screen.directory,
      widget.target,
    );
    if (result) removed();
    if (mounted) setState(() => _pending = false);
  }

  bool _available(DiscordPostReceipt post) =>
      widget.screen.account.sentChannelPosts.contains(post);

  void _begin(DiscordPostReceipt post, {required bool delete}) {
    if (!_ready ||
        _review != null ||
        _confirmation != null ||
        !_available(post)) {
      return;
    }
    setState(() {
      _review = _PostReview(post, delete);
      _editor.text = delete ? '' : post.text;
      _change = null;
    });
  }

  void _endReview() {
    _review = null;
    _editor.clear();
  }

  Future<void> _commit(_PostReview choice, String text) async {
    final post = choice.post;
    if (!_ready ||
        !identical(choice, _review) ||
        !_available(post) ||
        text != _editor.text ||
        !choice.delete &&
            (text == post.text || text.trim().isEmpty || text.length > 2000)) {
      return;
    }
    final screen = widget.screen;
    setState(() => _pending = true);
    final done = choice.delete
        ? await screen.account.deleteChannelPost(
            screen.owner,
            screen.directory,
            widget.target,
            post,
          )
        : await screen.account.editChannelPost(
            screen.owner,
            screen.directory,
            widget.target,
            post,
            text,
          );
    if (!mounted || !identical(choice, _review)) return;
    setState(() {
      _pending = false;
      if (done || !_available(post)) {
        _endReview();
        _receipt = null;
      }
      if (done) _change = choice.delete ? 'Post deleted.' : 'Post updated.';
    });
  }

  Widget _reviewPost(_PostReview choice, bool busy) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          choice.delete ? 'Delete this post from Discord?' : 'Edit this post',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        if (choice.delete)
          SelectableText(choice.post.text)
        else
          TextField(
            key: const ValueKey('discord-channel-edit-text'),
            controller: _editor,
            enabled: !busy,
            minLines: 2,
            maxLines: 6,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            decoration: const InputDecoration(labelText: 'Updated message'),
          ),
        const SizedBox(height: 12),
        ValueListenableBuilder(
          valueListenable: _editor,
          builder: (context, value, _) {
            final text = value.text;
            final invalid =
                !choice.delete &&
                (text.trim().isEmpty ||
                    text.length > 2000 ||
                    text == choice.post.text);
            return FilledButton(
              key: const ValueKey('discord-channel-post-confirm'),
              onPressed: busy || invalid || !_available(choice.post)
                  ? null
                  : () => _commit(choice, text),
              child: Text(
                choice.delete
                    ? 'Delete post'
                    : 'Save changes · ${text.length}/2000',
              ),
            );
          },
        ),
        TextButton(
          key: const ValueKey('discord-channel-post-cancel'),
          onPressed: _pending
              ? null
              : () {
                  if (mounted &&
                      widget.screen.visible() &&
                      identical(_review, choice)) {
                    setState(_endReview);
                  }
                },
          child: Text(l10nOf(context).actionCancel),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final busy =
        _pending ||
        widget.screen.account.busy ||
        widget.screen.account.retryAt != null;
    if (_review case final choice?) return _reviewPost(choice, busy);
    final posts = widget.screen.account.sentChannelPosts;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_receipt case final id?)
          Semantics(
            liveRegion: true,
            child: Text('Discord confirmed post $id.'),
          ),
        if (_change case final status?)
          Semantics(liveRegion: true, child: Text(status)),
        TextField(
          key: const ValueKey('discord-channel-text'),
          controller: _draft,
          enabled: !busy && _confirmation == null,
          minLines: 2,
          maxLines: 6,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          decoration: const InputDecoration(labelText: 'Message'),
        ),
        ValueListenableBuilder(
          valueListenable: _draft,
          builder: (context, value, _) {
            final text = value.text;
            return FilledButton.icon(
              key: const ValueKey('discord-channel-send'),
              onPressed:
                  busy ||
                      _confirmation != null ||
                      text.trim().isEmpty ||
                      text.length > 2000
                  ? null
                  : () => _send(text),
              icon: const Icon(Icons.send_outlined),
              label: Text('Post to channel · ${text.length}/2000'),
            );
          },
        ),
        if (posts.isNotEmpty && _confirmation == null)
          ExpansionTile(
            key: const ValueKey('discord-channel-recent'),
            tilePadding: EdgeInsets.zero,
            title: const Text('Posted this session'),
            subtitle: const Text('Up to 20 recent posts from this webhook'),
            children: [
              for (final post in posts)
                ListTile(
                  key: ObjectKey(post),
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    post.text,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        key: ValueKey('discord-channel-edit-${post.id}'),
                        tooltip: 'Edit post',
                        onPressed: busy
                            ? null
                            : () => _begin(post, delete: false),
                        icon: const Icon(Icons.edit_outlined),
                      ),
                      IconButton(
                        key: ValueKey('discord-channel-delete-${post.id}'),
                        tooltip: 'Delete post',
                        onPressed: busy
                            ? null
                            : () => _begin(post, delete: true),
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        const SizedBox(height: 24),
        if (_confirmation case final confirmation?) ...[
          const Text(
            'Remove this webhook from Discord? Existing posts will stay in the channel. Your unsent draft will be cleared.',
          ),
          FilledButton(
            key: const ValueKey('discord-channel-remove-confirm'),
            onPressed: busy ? null : () => _remove(confirmation),
            child: const Text('Remove from Discord'),
          ),
          TextButton(
            onPressed: busy
                ? null
                : () {
                    if (_ready) setState(() => _confirmation = null);
                  },
            child: Text(l10nOf(context).actionCancel),
          ),
        ] else
          TextButton(
            key: const ValueKey('discord-channel-remove'),
            onPressed: busy
                ? null
                : () {
                    if (_ready && _review == null) {
                      setState(() => _confirmation = Object());
                    }
                  },
            child: const Text('Remove webhook'),
          ),
        const Text(
          'The webhook stays on the server after sign-out. You can also remove it in Discord under Server Settings → Integrations.',
        ),
      ],
    );
  }
}

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_client.dart';
import 'route_visibility.dart';

class TelegramCreationScreen extends StatefulWidget {
  const TelegramCreationScreen({
    super.key,
    required this.client,
    required this.creator,
    required this.current,
  });
  final TelegramClient client;
  final TelegramCreation creator;
  bool get channel => creator.channel;
  final bool Function() current;
  @override
  State<TelegramCreationScreen> createState() => _TelegramCreationScreenState();
}

class _TelegramCreationScreenState extends State<TelegramCreationScreen> {
  final _title = TextEditingController();
  final _search = TextEditingController();
  TelegramCreation get _creator => widget.creator;
  TelegramRoomReview? _review;
  TelegramRoomResult? _result;
  int _revision = 0;
  bool _busy = false;
  bool _failed = false;
  bool _retired = false;
  bool get _current =>
      mounted && !_retired && widget.current() && _creator.current;
  bool get _visible {
    final state = WidgetsBinding.instance.lifecycleState;
    return _current &&
        (state == null || state == AppLifecycleState.resumed) &&
        allContainingRoutesCurrent(context);
  }

  @override
  void initState() {
    super.initState();
    widget.client.addListener(_changed);
    if (!widget.channel) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_visible && _revision == 0) _lookup();
      });
    }
  }

  @override
  void dispose() {
    widget.client.removeListener(_changed);
    _creator.close();
    _title.dispose();
    _search.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted || _retired || _current) return;
    setState(() {
      _retired = true;
      _review = null;
      _result = null;
      _title.clear();
      _search.clear();
      _creator.close();
    });
  }

  void _reset(String _) {
    _creator.directory.reset();
    setState(() {
      _revision++;
      _failed = _busy = false;
    });
  }

  Future<void> _lookup({bool more = false}) async {
    if (!_visible || _busy || _review != null || widget.channel) return;
    final query = _search.text.trim();
    final revision = ++_revision;
    bool valid() => _visible && revision == _revision && _review == null;
    setState(() {
      _busy = true;
      _failed = false;
    });
    var ok = false;
    try {
      // This picker only adds contacts. Do not query public names.
      if (!query.startsWith('@')) {
        ok = more
            ? await _creator.directory.next(stillCurrent: valid)
            : await _creator.directory.search(query, stillCurrent: valid);
      }
    } catch (_) {
      // A lookup error may include the user's private query.
    } finally {
      if (mounted && revision == _revision) {
        setState(() {
          _busy = false;
          _failed = !ok;
        });
      }
    }
  }

  void _toggle(TelegramPeer peer, bool include) {
    if (!_visible || _busy || _review != null) return;
    setState(() => _failed = !_creator.choose(peer, include));
  }

  void _prepare() {
    if (!_visible || _busy || _review != null) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _review = _creator.review(_title.text);
      _failed = _review == null;
    });
  }

  Future<void> _create(TelegramRoomReview review) async {
    bool valid() => _visible && identical(_review, review);
    if (!valid() || _busy || _creator.submitted) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    TelegramRoomResult? result;
    try {
      result = await _creator.createConfirmed(review, stillCurrent: valid);
    } catch (_) {
      // An uncertain reply is never resubmitted automatically.
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _result = result;
          _failed = result == null;
        });
      }
    }
    if (!mounted || !valid()) return;
    if (result?.chat != null && result?.failed?.isEmpty == true) {
      Navigator.pop(context, result!.chat);
    }
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    final target = _creator.target;
    final heading = target != null
        ? labels.uiAddMember170AD0
        : widget.channel
        ? labels.uiChannelValue76ED1D('').trim()
        : labels.uiNewGroupF9850C;
    if (!_current) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(labels.telegramStaleTarget)),
      );
    }
    final shown = _review;
    final result = _result;
    final chosen = {for (final user in _creator.selected) user.userId: user};
    final rows = _creator.directory.peers;
    return Scaffold(
      appBar: AppBar(title: Text('Telegram · $heading')),
      body: SafeArea(
        child: ListView(
          key: ValueKey(shown),
          padding: const EdgeInsets.all(16),
          children: [
            if (_busy) const LinearProgressIndicator(),
            if (_failed) Text(labels.uiUnavailable2C9C1F),
            if (target != null)
              ListTile(
                title: Text(target.title),
                subtitle: Text('#${target.id}'),
                trailing: Text('${chosen.length} / ${_creator.limit}'),
              ),
            if (shown == null) ...[
              if (target == null)
                TextField(
                  key: const ValueKey('telegram-create-title'),
                  controller: _title,
                  maxLength: 128,
                  autocorrect: false,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(
                    labelText: widget.channel
                        ? heading
                        : labels.uiGroupNameEBB7E1,
                  ),
                ),
              if (chosen.isNotEmpty)
                Wrap(
                  spacing: 6,
                  children: [
                    for (final user in chosen.values)
                      InputChip(
                        label: Text(user.name),
                        onDeleted: _busy ? null : () => _toggle(user, false),
                      ),
                  ],
                ),
              FilledButton(
                key: const ValueKey('telegram-create-review'),
                onPressed: _busy || target != null && chosen.isEmpty
                    ? null
                    : _prepare,
                child: Text(labels.actionContinue),
              ),
              if (!widget.channel) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _search,
                  textInputAction: TextInputAction.search,
                  autocorrect: false,
                  onChanged: _reset,
                  onSubmitted: (_) => _lookup(),
                  decoration: InputDecoration(
                    labelText: labels.searchContacts,
                    suffixIcon: IconButton(
                      tooltip: labels.actionSearch,
                      onPressed: _busy ? null : () => _lookup(),
                      icon: const Icon(Icons.search),
                    ),
                  ),
                ),
                for (final user in rows)
                  CheckboxListTile(
                    key: ObjectKey(user),
                    title: Text(user.name),
                    subtitle: Text('#${user.userId}'),
                    value: chosen.containsKey(user.userId),
                    onChanged:
                        _busy ||
                            chosen.length >= _creator.limit &&
                                !chosen.containsKey(user.userId)
                        ? null
                        : (include) => _toggle(
                            chosen[user.userId] ?? user,
                            include == true,
                          ),
                  ),
                if (_creator.directory.hasMore)
                  TextButton(
                    onPressed: _busy ? null : () => _lookup(more: true),
                    child: Text(
                      MaterialLocalizations.of(context).nextPageTooltip,
                    ),
                  ),
              ],
            ] else ...[
              if (target == null)
                Text(
                  shown.title,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
              if (result != null) ...[
                if (result.failed == null || result.chat == null)
                  Text(labels.uiUnavailable2C9C1F),
                if (result.failed?.isNotEmpty == true) ...[
                  Text(labels.inviteAddFailed),
                  for (final peer in result.failed!)
                    ListTile(
                      title: Text(peer.name),
                      subtitle: Text('#${peer.userId}'),
                    ),
                ],
                if (result.chat != null)
                  FilledButton(
                    onPressed: () {
                      if (_visible) Navigator.pop(context, result.chat);
                    },
                    child: Text(labels.uiOpenCF9B77),
                  ),
              ] else if (!_creator.submitted) ...[
                if (shown.members.isNotEmpty) ...[
                  Text(labels.uiValueMembersCEF563(shown.members.length)),
                  for (final peer in shown.members)
                    ListTile(
                      title: Text(peer.name),
                      subtitle: Text('#${peer.userId}'),
                    ),
                ],
                FilledButton(
                  key: const ValueKey('telegram-create-confirm'),
                  onPressed: _busy ? null : () => _create(shown),
                  child: Text(
                    target != null
                        ? labels.uiAddMember170AD0
                        : widget.channel
                        ? labels.actionCreate
                        : labels.groupCreate,
                  ),
                ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _review = null;
                          _failed = false;
                        }),
                  child: Text(labels.actionBack),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

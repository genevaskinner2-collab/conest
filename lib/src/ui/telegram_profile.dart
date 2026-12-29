import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_profile.dart';
import 'route_visibility.dart';

class TelegramProfileScreen extends StatefulWidget {
  const TelegramProfileScreen({
    super.key,
    required this.profile,
    required this.session,
    required this.current,
  });
  final TelegramProfile profile;
  final Listenable session;
  final bool Function() current;

  @override
  State<TelegramProfileScreen> createState() => _TelegramProfileScreenState();
}

enum _Editing { name, bio }

class _TelegramProfileScreenState extends State<TelegramProfileScreen> {
  final _text = TextEditingController();
  TelegramDetails? _details;
  _Editing? _editing;
  bool _busy = false;
  bool _failed = false;
  bool _retired = false;
  bool _confirmJoin = false;
  bool _requested = false;
  bool get _current =>
      mounted && !_retired && widget.current() && widget.profile.current;
  bool get _visible {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return _current &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        allContainingRoutesCurrent(context);
  }

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
    _load();
  }

  void _changed() {
    if (!mounted || _retired || _current) return;
    setState(() {
      _retired = true;
      _details = null;
      _editing = null;
      _text.clear();
    });
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!_current || _busy) return;
    setState(() {
      _busy = true;
      _failed = false;
      _editing = null;
      _confirmJoin = false;
      _details = null;
      _text.clear();
    });
    try {
      final data = await widget.profile.load();
      if (_current) _details = data;
    } catch (_) {
      if (_current) _failed = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _join(TelegramDetails shown) async {
    bool valid() => _visible && identical(_details, shown) && _confirmJoin;
    if (_busy || !valid()) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    var outcome = TelegramJoin.rejected;
    try {
      outcome = await widget.profile.joinConfirmed(shown, stillCurrent: valid);
    } catch (_) {
      // Keep errors local to this view.
    }
    if (!mounted || !_current) return;
    setState(() {
      _busy = false;
      _confirmJoin = false;
      _requested = outcome == TelegramJoin.requested;
      _failed = outcome == TelegramJoin.rejected;
    });
    if (outcome == TelegramJoin.joined && _visible) {
      Navigator.pop(context);
    } else if (_requested) {
      await _load();
    }
  }

  void _edit(TelegramDetails shown, _Editing? field) {
    if (!_visible ||
        !widget.profile.own ||
        _busy ||
        !identical(shown, _details)) {
      return;
    }
    setState(() {
      _editing = field;
      _text.text = switch (field) {
        _Editing.name => shown.firstName ?? '',
        _Editing.bio => shown.description ?? '',
        null => '',
      };
    });
  }

  Future<void> _save(TelegramDetails shown, {TelegramMute? mute}) async {
    final editing = _editing;
    final value = _text.text;
    bool valid() =>
        _visible &&
        identical(shown, _details) &&
        editing == _editing &&
        value == _text.text;
    if (_busy || !valid()) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    var accepted = false;
    try {
      final profile = widget.profile;
      accepted = await switch (editing) {
        _Editing.bio => profile.changeBio(shown, value, stillCurrent: valid),
        _Editing.name => profile.changeName(shown, value, stillCurrent: valid),
        null => profile.mute(shown, mute!, stillCurrent: valid),
      };
    } catch (_) {
      // Service errors can contain private profile information.
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!_current) return;
    if (!accepted) {
      setState(() => _failed = true);
      return;
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    final own = widget.profile.own;
    final details = _details;
    final editing = _editing;
    final title = own ? labels.settingsAccount : labels.uiChatDetails15DAEC;
    final options = {
      TelegramMute.unmuted: labels.uiUnmute7044C3,
      TelegramMute.hour: labels.muteForHour,
      TelegramMute.eightHours: labels.muteForEightHours,
      TelegramMute.day: labels.muteForDay,
      TelegramMute.indefinite: labels.muteUntilUnmuted,
      TelegramMute.inherited: labels.autoMediaUseDefaults,
    };
    return Scaffold(
      appBar: AppBar(title: Text('Telegram · $title')),
      body: !_current
          ? Center(child: Text(labels.telegramStaleTarget))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_busy) const LinearProgressIndicator(),
                if (_failed)
                  ListTile(
                    title: Text(labels.uiUnavailable2C9C1F),
                    trailing: TextButton(
                      onPressed: _busy
                          ? null
                          : () {
                              if (_visible) _load();
                            },
                      child: Text(labels.devicesSyncRefresh),
                    ),
                  ),
                if (details != null) ...[
                  Text(
                    details.title,
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  if (details.username case final username?)
                    SelectableText('@$username'),
                  const SizedBox(height: 12),
                  if (editing != null) ...[
                    TextField(
                      key: const ValueKey('telegram-profile-editor'),
                      controller: _text,
                      enabled: !_busy,
                      autocorrect: false,
                      enableSuggestions: false,
                      maxLines: editing == _Editing.name ? 1 : 4,
                      maxLength: editing == _Editing.name ? 64 : null,
                      decoration: InputDecoration(
                        labelText: editing == _Editing.name
                            ? labels.onbDisplayName
                            : labels.uiDescriptionBio505243,
                        suffixText: editing == _Editing.name
                            ? details.lastName
                            : null,
                      ),
                    ),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      children: [
                        TextButton(
                          onPressed: _busy ? null : () => _edit(details, null),
                          child: Text(
                            MaterialLocalizations.of(context).cancelButtonLabel,
                          ),
                        ),
                        FilledButton(
                          key: const ValueKey('telegram-profile-save'),
                          onPressed: _busy ? null : () => _save(details),
                          child: Text(
                            editing == _Editing.name
                                ? labels.uiSaveNameE73831
                                : labels.uiSaveBioBE2711,
                          ),
                        ),
                      ],
                    ),
                  ] else ...[
                    if (details.description?.isNotEmpty == true)
                      SelectableText(details.description!),
                    if (details.members case final count?)
                      Text(labels.uiValueMembersCEF563(count)),
                    if (_requested)
                      Text(labels.uiRequestValueE6C033(labels.uiSent27E770))
                    else if (details.canJoin && !_failed)
                      if (!_confirmJoin)
                        OutlinedButton(
                          key: const ValueKey('telegram-review-join'),
                          onPressed: _busy
                              ? null
                              : () => setState(() => _confirmJoin = true),
                          child: Text(labels.uiJoinE0D731),
                        )
                      else
                        Wrap(
                          spacing: 8,
                          children: [
                            TextButton(
                              onPressed: _busy
                                  ? null
                                  : () => setState(() => _confirmJoin = false),
                              child: Text(labels.actionCancel),
                            ),
                            FilledButton(
                              key: const ValueKey('telegram-confirm-join'),
                              onPressed: _busy ? null : () => _join(details),
                              child: Text(
                                '${labels.uiJoinE0D731} @${details.username}',
                              ),
                            ),
                          ],
                        ),
                    if (own) ...[
                      ListTile(
                        key: const ValueKey('telegram-edit-name'),
                        leading: const Icon(Icons.edit_outlined),
                        title: Text(labels.uiChangeNameE46692),
                        onTap: _busy
                            ? null
                            : () => _edit(details, _Editing.name),
                      ),
                      if (details.description != null)
                        ListTile(
                          key: const ValueKey('telegram-edit-bio'),
                          leading: const Icon(Icons.description_outlined),
                          title: Text(labels.uiDescriptionBio505243),
                          onTap: _busy
                              ? null
                              : () => _edit(details, _Editing.bio),
                        ),
                    ],
                    if (!own && details.muted != null)
                      ListTile(
                        leading: Icon(
                          details.muted!
                              ? Icons.notifications_off_outlined
                              : Icons.notifications_outlined,
                        ),
                        title: Text(labels.uiMessageNotifications595635),
                        trailing: PopupMenuButton<TelegramMute>(
                          key: const ValueKey('telegram-mute-options'),
                          enabled: !_busy,
                          onSelected: (duration) =>
                              _save(details, mute: duration),
                          itemBuilder: (_) => [
                            for (final option in options.entries)
                              PopupMenuItem(
                                value: option.key,
                                child: Text(option.value),
                              ),
                          ],
                        ),
                      ),
                  ],
                ],
              ],
            ),
    );
  }
}

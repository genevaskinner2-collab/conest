import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_locales.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_models.dart';
import 'route_visibility.dart';

/// Manually entered invitations stay separate from the contact search field.
class TelegramInvitationScreen extends StatefulWidget {
  const TelegramInvitationScreen({
    super.key,
    required this.client,
    required this.invitation,
    required this.current,
  });
  final TelegramClient client;
  final TelegramInvitation invitation;
  final bool Function() current;

  @override
  State<TelegramInvitationScreen> createState() =>
      _TelegramInvitationScreenState();
}

class _TelegramInvitationScreenState extends State<TelegramInvitationScreen>
    with WidgetsBindingObserver {
  final _input = TextEditingController();
  TelegramInvitation get _invitation => widget.invitation;
  TelegramInviteReview? _shown;
  TgChat? _joined;
  bool _retired = false;
  bool _requested = false;
  bool _busy = false;
  bool _failed = false;
  bool get _active => mounted && widget.current() && _invitation.current;

  bool _visible() {
    final state = WidgetsBinding.instance.lifecycleState;
    return _active &&
        (state == null || state == AppLifecycleState.resumed) &&
        allContainingRoutesCurrent(context);
  }

  @override
  void initState() {
    super.initState();
    widget.client.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    widget.client.removeListener(_changed);
    WidgetsBinding.instance.removeObserver(this);
    _input.dispose();
    _invitation.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _retire();
  }

  void _changed() {
    if (!_active ||
        _joined != null &&
            (!identical(widget.client.chats[_joined!.id], _joined) ||
                _shown?.title != _joined!.title)) {
      _retire();
    }
  }

  void _retire() {
    if (!mounted || _retired) return;
    _retired = true;
    _input.clear();
    _invitation.close();
    setState(() {
      _shown = null;
      _joined = null;
    });
  }

  Future<void> _review() async {
    if (_busy || _shown != null || _invitation.submitted || !_visible()) return;
    final value = _input.text;
    _input.clear();
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _failed = false;
    });
    final result = await _invitation.review(value, stillCurrent: _visible);
    if (!_active) return;
    setState(() {
      _shown = result;
      _failed = result == null;
      _busy = false;
    });
  }

  Future<void> _confirm(TelegramInviteReview shown) async {
    bool valid() => _visible() && identical(shown, _shown);
    if (_busy || _invitation.submitted || !valid()) return;
    setState(() => _busy = true);
    final result = await _invitation.joinConfirmed(shown, stillCurrent: valid);
    if (!_active) return;
    setState(() {
      _busy = false;
      _failed = result == null;
      if (_failed) _shown = null;
      _requested = result?.requested == true;
      _joined = result?.chat;
    });
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    final shown = _shown;
    final joined = _joined;
    return Scaffold(
      appBar: AppBar(title: Text(labels.uiJoinWithAnInviteC76024)),
      body: !_active
          ? Center(child: Text(labels.uiUnavailable2C9C1F))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_busy) const LinearProgressIndicator(),
                if (_failed)
                  Text(
                    _invitation.submitted
                        ? labels.telegramJoinUnknown
                        : labels.telegramInviteFailed,
                  ),
                if (shown == null && !_invitation.submitted) ...[
                  TextField(
                    key: const ValueKey('telegram-invite-link'),
                    controller: _input,
                    enabled: !_busy,
                    maxLength: 160,
                    maxLengthEnforcement: MaxLengthEnforcement.none,
                    obscureText: true,
                    enableIMEPersonalizedLearning: false,
                    autofillHints: null,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: labels.telegramInviteLink,
                      hintText: 'https://t.me/+…',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    key: const ValueKey('telegram-invite-review'),
                    onPressed: _busy ? null : _review,
                    child: Text(labels.uiReviewE29A79),
                  ),
                ] else if (shown != null) ...[
                  Text(
                    shown.title,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  Text(
                    shown.channel
                        ? (shown.isPublic
                              ? labels.telegramPublicChannel
                              : labels.telegramPrivateChannel)
                        : (shown.isPublic
                              ? labels.telegramPublicGroup
                              : labels.telegramPrivateGroup),
                  ),
                  if (shown.members > 0)
                    Text(labels.uiValueMembersCEF563(shown.members)),
                  const SizedBox(height: 16),
                  if (_requested)
                    Text(labels.telegramJoinPending)
                  else if (joined != null) ...[
                    Text(labels.telegramJoined),
                    FilledButton(
                      key: const ValueKey('telegram-invite-open'),
                      onPressed: () {
                        if (_visible() &&
                            identical(widget.client.chats[joined.id], joined) &&
                            shown.title == joined.title) {
                          Navigator.pop(context, joined);
                        }
                      },
                      child: Text(labels.uiOpenCF9B77),
                    ),
                  ] else
                    FilledButton(
                      key: const ValueKey('telegram-invite-confirm'),
                      onPressed: _busy ? null : () => _confirm(shown),
                      child: Text(
                        shown.approval
                            ? labels.telegramRequestJoin
                            : labels.uiJoinE0D731,
                      ),
                    ),
                ],
              ],
            ),
    );
  }
}

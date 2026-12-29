import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_delivery.dart';
import '../telegram/telegram_models.dart';
import 'route_visibility.dart';

/// Poll text belongs only to this dialog. A review names the destination
/// and shows the question and answers after all outgoing rules ran.
class TelegramPollComposer extends StatefulWidget {
  const TelegramPollComposer({
    super.key,
    required this.client,
    required this.chat,
    required this.session,
    required this.current,
  });
  final TelegramClient client;
  final TgChat chat;
  final Listenable session;
  final bool Function() current;

  @override
  State<TelegramPollComposer> createState() => _TelegramPollComposerState();
}

class _TelegramPollComposerState extends State<TelegramPollComposer> {
  final _question = TextEditingController();
  final _options = TextEditingController();
  TelegramPollReview? _review;
  bool _sending = false;
  bool _retired = false;
  bool _invalid = false;
  TelegramDelivery? _result;

  bool get _active =>
      mounted && !_retired && widget.current() && (_review?.current ?? true);
  bool get _visible =>
      _active &&
      allContainingRoutesCurrent(context) &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
  }

  void _changed() {
    if (!mounted || _retired || _active) return;
    setState(() {
      _retired = true;
      _review = null;
    });
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    _question.dispose();
    _options.dispose();
    super.dispose();
  }

  void _prepare() {
    if (!_visible || _review != null || _sending) return;
    final review = TelegramPollReview.prepare(
      widget.client,
      widget.chat,
      _question.text,
      _options.text,
    );
    setState(() {
      _result = null;
      _invalid = review == null;
      _review = review;
    });
  }

  Future<void> _confirm(TelegramPollReview item) async {
    bool current() => _visible && identical(_review, item);
    if (_sending || _result != null || !current()) return;
    setState(() => _sending = true);
    final outcome = await item.sendConfirmed(stillCurrent: current);
    if (!mounted) return;
    if (outcome == TelegramDelivery.sent && current()) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _sending = false;
      _result = outcome;
      if (outcome == TelegramDelivery.failed) _review = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final active = _active;
    final item = _review;
    final locked =
        _sending ||
        _result == TelegramDelivery.pending ||
        _result == TelegramDelivery.invalid ||
        _result == TelegramDelivery.sent;
    return AlertDialog(
      scrollable: true,
      title: Text(
        active ? l10n.telegramAnonymousPoll : l10n.uiUnavailable2C9C1F,
      ),
      content: !active
          ? null
          : SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.chat.kind == TgChatKind.channel
                        ? l10n.uiChannelValue76ED1D(widget.chat.title)
                        : '${l10n.uiGroup171A06} · ${widget.chat.title}',
                  ),
                  if (item == null) ...[
                    TextField(
                      key: const ValueKey('telegram-poll-question'),
                      controller: _question,
                      maxLength: 255,
                      decoration: InputDecoration(
                        labelText: l10n.uiQuestion002FF5,
                      ),
                    ),
                    TextField(
                      key: const ValueKey('telegram-poll-options'),
                      controller: _options,
                      minLines: 2,
                      maxLines: 10,
                      maxLength: 2048,
                      decoration: InputDecoration(
                        labelText: l10n.uiOptionsOnePerLine62FF3D,
                        counterText: '',
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      l10n.telegramPollGuidance,
                      style: _invalid
                          ? TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            )
                          : null,
                    ),
                    if (_invalid || _result == TelegramDelivery.failed)
                      Text(l10n.uiNotSentBE2B9D),
                  ] else ...[
                    Text('${l10n.settingsAccount} · ${item.account}'),
                    const Divider(),
                    Text(
                      item.fields.first,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    for (final label in item.fields.skip(1)) Text('• $label'),
                    if (_sending)
                      const LinearProgressIndicator()
                    else if (locked)
                      Text(
                        _result == TelegramDelivery.sent
                            ? l10n.uiSent27E770
                            : l10n.telegramPollUnconfirmed,
                      ),
                  ],
                ],
              ),
            ),
      actions: [
        TextButton(
          onPressed: () {
            if (mounted && allContainingRoutesCurrent(context)) {
              Navigator.pop(context);
            }
          },
          child: Text(l10n.actionClose),
        ),
        if (active && !locked)
          if (item == null)
            FilledButton(
              key: const ValueKey('telegram-poll-review'),
              onPressed: _prepare,
              child: Text(l10n.uiReviewE29A79),
            )
          else ...[
            TextButton(
              onPressed: () {
                if (_visible && !_sending && identical(item, _review)) {
                  setState(() => _review = null);
                }
              },
              child: Text(l10n.xmppEdit),
            ),
            FilledButton(
              key: const ValueKey('telegram-poll-publish'),
              onPressed: () => _confirm(item),
              child: Text(l10n.uiCreatePoll8F5663),
            ),
          ],
      ],
    );
  }
}

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_delivery.dart';
import '../telegram/telegram_models.dart';
import 'route_visibility.dart';
import 'telegram_section_limit.dart';

/// Hidden text stays local to one visible route, outside ordinary drafts.
class TelegramSpoilerComposer extends StatefulWidget {
  const TelegramSpoilerComposer({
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
  State<TelegramSpoilerComposer> createState() =>
      _TelegramSpoilerComposerState();
}

class _TelegramSpoilerComposerState extends State<TelegramSpoilerComposer>
    with WidgetsBindingObserver {
  final _parts = ['', '', ''];
  bool _retired = false;
  bool _busy = false;
  bool _invalid = false;
  TelegramSpoilerReview? _shown;
  TelegramDelivery? _result;

  bool get _visible =>
      mounted &&
      !_retired &&
      widget.current() &&
      (_shown?.current ?? true) &&
      allContainingRoutesCurrent(context) &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_visible) _retire();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && !_retired && state != AppLifecycleState.resumed) {
      setState(_retire);
    }
  }

  void _changed() {
    if (mounted && !_retired && !_visible) setState(_retire);
  }

  void _retire() {
    _retired = true;
    _parts.clear();
    _shown = null;
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    WidgetsBinding.instance.removeObserver(this);
    _retire();
    super.dispose();
  }

  bool get _removable =>
      _parts.length > 3 &&
      _parts.last.isEmpty &&
      _parts[_parts.length - 2].isEmpty;
  void _review() {
    if (_busy || _shown != null || !_visible) return;
    final next = TelegramSpoilerReview.prepare(
      widget.client,
      widget.chat,
      _parts,
    );
    FocusScope.of(context).unfocus();
    setState(() {
      _invalid = next == null;
      _result = null;
      _shown = next;
    });
  }

  Future<void> _submit(TelegramSpoilerReview shown) async {
    bool active() => _visible && identical(_shown, shown);
    if (_busy || _result != null || !active()) return;
    setState(() => _busy = true);
    final result = await shown.sendConfirmed(stillCurrent: active);
    if (!mounted || !active()) return;
    if (result == TelegramDelivery.sent || result == TelegramDelivery.pending) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _busy = false;
      _result = result;
      if (result == TelegramDelivery.failed) _shown = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    if (!_visible) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(labels.uiUnavailable2C9C1F)),
      );
    }
    final shown = _shown;
    return Scaffold(
      appBar: AppBar(title: Text(labels.telegramNewSpoiler)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              widget.chat.title,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            Text(labels.telegramSpoilerHint),
            if (shown == null) ...[
              for (var i = 0; i < _parts.length; i++)
                TextFormField(
                  key: ValueKey('telegram-spoiler-compose-$i'),
                  initialValue: _parts[i],
                  inputFormatters: [
                    telegramSectionLimit(_parts, i, composing: true),
                  ],
                  maxLines: 5,
                  minLines: 1,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  decoration: InputDecoration(
                    prefixIcon: Icon(
                      i.isOdd
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                    ),
                    labelText: i.isOdd
                        ? labels.telegramHiddenText
                        : labels.telegramVisibleText,
                  ),
                  onChanged: (value) {
                    if (_retired || _shown != null || i >= _parts.length) {
                      return;
                    }
                    final previous = _removable;
                    _parts[i] = value;
                    if (previous != _removable) setState(() {});
                  },
                ),
              Row(
                children: [
                  if (_parts.length < 17)
                    Expanded(
                      child: TextButton.icon(
                        key: const ValueKey('telegram-spoiler-add'),
                        onPressed: () {
                          if (_visible) setState(() => _parts.addAll(['', '']));
                        },
                        icon: const Icon(Icons.add),
                        label: Text(labels.telegramAddSpoiler),
                      ),
                    ),
                  if (_parts.length > 3)
                    IconButton(
                      key: const ValueKey('telegram-spoiler-remove'),
                      onPressed: _removable
                          ? () {
                              if (_visible && _removable) {
                                setState(
                                  () => _parts.removeRange(
                                    _parts.length - 2,
                                    _parts.length,
                                  ),
                                );
                              }
                            }
                          : null,
                      tooltip: labels.uiRemoveE96390,
                      icon: const Icon(Icons.remove_circle_outline),
                    ),
                ],
              ),
              if (_invalid) Text(labels.telegramSpoilerInvalid),
              if (_result == TelegramDelivery.failed)
                Text(labels.uiNotSentBE2B9D),
              FilledButton(
                key: const ValueKey('telegram-spoiler-review'),
                onPressed: _review,
                child: Text(labels.uiReviewE29A79),
              ),
            ] else ...[
              Text('${labels.settingsAccount} · ${shown.account}'),
              const Divider(),
              Text(shown.preview),
              const SizedBox(height: 16),
              if (_busy)
                const LinearProgressIndicator()
              else if (_result != null)
                Text(labels.telegramPollUnconfirmed)
              else ...[
                FilledButton(
                  key: const ValueKey('telegram-spoiler-send'),
                  onPressed: () => _submit(shown),
                  child: Text(labels.composerSend),
                ),
                TextButton(
                  onPressed: () {
                    if (_visible) setState(() => _shown = null);
                  },
                  child: Text(labels.xmppEdit),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

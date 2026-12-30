import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_models.dart';
import '../telegram/telegram_service.dart';

/// Keep unconfirmed destinations out of the ordinary switches. A review
/// never changes the vault until the user explicitly saves a selection.
class TelegramRelayReviewPanel extends StatefulWidget {
  const TelegramRelayReviewPanel({
    super.key,
    required this.service,
    required this.enabled,
    required this.current,
  });
  final TelegramService service;
  final bool enabled;
  final bool Function() current;

  @override
  State<TelegramRelayReviewPanel> createState() =>
      _TelegramRelayReviewPanelState();
}

class _TelegramRelayReviewPanelState extends State<TelegramRelayReviewPanel> {
  TelegramRelayReview? _review;
  final _selected = <TgChat>{};
  bool _saved = false;
  bool _stale = false;
  bool _saving = false;
  bool _failed = false;

  void _clear({bool stale = false}) {
    _review?.cancel();
    _review = null;
    _selected.clear();
    _saved = false;
    _stale = stale;
    _saving = false;
    _failed = false;
  }

  @override
  void initState() {
    super.initState();
    widget.service.addListener(_changed);
  }

  @override
  void didUpdateWidget(TelegramRelayReviewPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(widget.service, oldWidget.service)) return;
    oldWidget.service.removeListener(_changed);
    widget.service.addListener(_changed);
    _clear();
  }

  @override
  void dispose() {
    widget.service.removeListener(_changed);
    _review?.cancel();
    super.dispose();
  }

  void _changed() {
    if (mounted && _review?.current == false) {
      setState(() => _clear(stale: true));
    }
  }

  bool _canUse(TelegramRelayReview? review) {
    final state = WidgetsBinding.instance.lifecycleState;
    return mounted &&
        widget.enabled &&
        (state == null || state == AppLifecycleState.resumed) &&
        identical(review, _review) &&
        (review?.current ?? true) &&
        widget.current();
  }

  Future<void> _save(TelegramRelayReview review) async {
    if (_saving || !_canUse(review)) return;
    setState(() {
      _saving = true;
      _failed = false;
    });
    final saved = await review.save(saved: _saved, selected: _selected);
    if (!mounted || !identical(review, _review)) return;
    setState(() {
      if (saved || !review.current) {
        _clear(stale: !saved);
      } else {
        _saving = false;
        _failed = true;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final review = _review;
    final chats = review?.chats.toList(growable: false) ?? const <TgChat>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.telegramRelayPaused,
          key: const ValueKey('telegram-relay-paused'),
        ),
        if (_stale) Text(l10n.telegramStaleTarget),
        if (review == null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              key: const ValueKey('telegram-review-relay'),
              icon: const Icon(Icons.checklist_outlined),
              label: Text(l10n.uiReviewE29A79),
              onPressed: !widget.enabled
                  ? null
                  : () {
                      if (!_canUse(null)) return;
                      setState(() {
                        _stale = false;
                        _review = widget.service.reviewRelay();
                      });
                    },
            ),
          )
        else ...[
          Text(l10n.telegramRelayReview),
          Text(l10n.telegramRelayNote),
          if (review.savedMessages)
            CheckboxListTile(
              key: const ValueKey('telegram-review-saved'),
              title: Text(l10n.telegramRelaySaved),
              contentPadding: EdgeInsets.zero,
              value: _saved,
              onChanged: !widget.enabled || _saving
                  ? null
                  : (on) {
                      if (!_saving && _canUse(review)) {
                        setState(() => _saved = on == true);
                      }
                    },
            ),
          if (chats.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 224),
              child: ListView.builder(
                primary: false,
                shrinkWrap: true,
                itemCount: chats.length,
                itemBuilder: (_, index) {
                  final chat = chats[index];
                  return CheckboxListTile(
                    key: ValueKey('telegram-review-chat-${chat.id}'),
                    title: Text(
                      chat.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    contentPadding: EdgeInsets.zero,
                    value: _selected.contains(chat),
                    onChanged: !widget.enabled || _saving
                        ? null
                        : (on) {
                            if (_saving || !_canUse(review)) return;
                            setState(() {
                              if (on == true) {
                                _selected.add(chat);
                              } else {
                                _selected.remove(chat);
                              }
                            });
                          },
                  );
                },
              ),
            ),
          if (_failed) Text(l10n.settingsActionFailed),
          if (_saving) const LinearProgressIndicator(),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                key: const ValueKey('telegram-review-cancel'),
                onPressed: !widget.enabled
                    ? null
                    : () {
                        if (_canUse(review)) setState(_clear);
                      },
                child: Text(l10n.actionCancel),
              ),
              FilledButton(
                key: const ValueKey('telegram-review-save'),
                onPressed: !widget.enabled || _saving
                    ? null
                    : () => _save(review),
                child: Text(l10n.actionSave),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

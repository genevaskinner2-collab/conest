import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_delivery.dart';

/// An isolated comment editor. Cancelling review leaves this text here,
/// without touching a draft in the channel or in the linked group.
class TelegramCommentComposer extends StatefulWidget {
  const TelegramCommentComposer({
    super.key,
    required this.history,
    required this.current,
  });
  final TelegramEarlierHistory history;
  final bool Function() current;

  @override
  State<TelegramCommentComposer> createState() =>
      _TelegramCommentComposerState();
}

class _TelegramCommentComposerState extends State<TelegramCommentComposer> {
  final _text = TextEditingController();
  DialogRoute<bool>? _review;
  bool _busy = false;
  TelegramDelivery? _delivery;

  @override
  void dispose() {
    final dialog = _review;
    _review = null;
    if (dialog != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
      });
    }
    _text.dispose();
    super.dispose();
  }

  Future<bool> _confirm(TelegramCommentReply item) async {
    final l10n = l10nOf(context);
    void answer(BuildContext context, bool send) {
      if (mounted &&
          context.mounted &&
          _review?.isCurrent == true &&
          identical(ModalRoute.of(context), _review)) {
        Navigator.pop(context, send && item.current);
      }
    }

    final dialog = DialogRoute<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.telegramComments),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('${l10n.uiGroup171A06} · ${item.group}'),
              Text('${l10n.settingsAccount} · ${item.account}'),
              const Divider(),
              Text(item.text),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('telegram-comment-cancel'),
            onPressed: () => answer(context, false),
            child: Text(l10n.actionCancel),
          ),
          FilledButton(
            key: const ValueKey('telegram-comment-confirm'),
            onPressed: () => answer(context, true),
            child: Text(l10n.uiSendNowDAE330),
          ),
        ],
      ),
    );
    // While the user reviews a reply, no TDLib operation is running.
    // Keep controls locked without animating behind the modal.
    setState(() => _review = dialog);
    try {
      return await Navigator.of(context, rootNavigator: true).push(dialog) ==
          true;
    } finally {
      if (mounted && identical(_review, dialog)) setState(() => _review = null);
    }
  }

  Future<void> _submit() async {
    final page = widget.history;
    final input = _text.text;
    bool current() =>
        mounted &&
        identical(widget.history, page) &&
        widget.current() &&
        _text.text == input;
    if (_busy ||
        !current() ||
        !page.canComposeComment ||
        input.trim().isEmpty) {
      return;
    }
    setState(() {
      _busy = true;
      _delivery = null;
    });
    try {
      final item = await page.reviewComment(input, stillCurrent: current);
      if (!current()) return;
      if (item == null || !item.current) {
        setState(() => _delivery = TelegramDelivery.failed);
        return;
      }
      if (!await _confirm(item) || !current()) return;
      final result = await item.sendConfirmed(stillCurrent: current);
      if (!mounted || !page.current || _text.text != input) return;
      if (result == TelegramDelivery.sent) _text.clear();
      setState(() => _delivery = result);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final enabled = !_busy && widget.history.canComposeComment;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              key: const ValueKey('telegram-comment-field'),
              enabled: enabled,
              controller: _text,
              autocorrect: false,
              enableSuggestions: false,
              maxLength: 4096,
              maxLines: 3,
              minLines: 1,
              onChanged: (_) {
                if (_delivery != null) setState(() => _delivery = null);
              },
              decoration: InputDecoration(
                hintText: l10n.uiWriteAReply0A58E1,
                counterText: '',
                helperText: switch (_delivery) {
                  TelegramDelivery.sent => l10n.uiSent27E770,
                  TelegramDelivery.failed => l10n.uiNotSentBE2B9D,
                  TelegramDelivery.invalid ||
                  TelegramDelivery.pending => l10n.deliveryPending,
                  null => null,
                },
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('telegram-comment-review'),
            tooltip: l10n.menuReply,
            icon: _busy && _review == null
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.reply),
            onPressed: enabled ? _submit : null,
          ),
        ],
      ),
    );
  }
}

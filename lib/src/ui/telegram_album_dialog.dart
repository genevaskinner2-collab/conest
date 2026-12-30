import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_client.dart';
import 'route_visibility.dart';

/// Keep caption text local to this review. A nonempty caption is filtered
/// and displayed exactly as it will be attached before Send is offered.
class TelegramAlbumDialog extends StatefulWidget {
  const TelegramAlbumDialog({
    super.key,
    required this.review,
    required this.allowCaption,
    required this.current,
  });

  final TelegramAlbumReview review;
  final bool allowCaption;
  final bool Function() current;

  @override
  State<TelegramAlbumDialog> createState() => _TelegramAlbumDialogState();
}

class _TelegramAlbumDialogState extends State<TelegramAlbumDialog> {
  late TelegramAlbumReview _item = widget.review;
  final _text = TextEditingController();
  bool _checking = false;
  bool _preview = false;
  bool _hasText = false;
  String? _error;

  bool get _visible {
    final state = WidgetsBinding.instance.lifecycleState;
    return mounted &&
        (state == null || state == AppLifecycleState.resumed) &&
        widget.current() &&
        _item.current &&
        allContainingRoutesCurrent(context);
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _proceed() async {
    if (_checking || !_visible) return;
    if (_preview || !_hasText && _item.caption.isEmpty) {
      Navigator.pop(context, _item);
      return;
    }
    final labels = l10nOf(context);
    final draft = _text.text;
    setState(() {
      _checking = true;
      _error = null;
    });
    TelegramAlbumReview? reviewed;
    var reason = labels.uiUnavailable2C9C1F;
    try {
      reviewed = await _item.reviewCaption(
        draft,
        stillCurrent: () => _visible && _text.text == draft,
      );
    } on TelegramFilterBlocked {
      reason = labels.telegramFilterBlocked;
    } on TelegramAlbumCaptionTooLong catch (error) {
      reason = '${labels.uiCaption3428D9} · ${error.length} / ${error.limit}';
    } catch (_) {
      // Do not show TDLib diagnostics, text or local file paths.
    }
    if (!mounted) return;
    final next = reviewed;
    setState(() {
      _checking = false;
      if (next == null) {
        _error = reason;
      } else {
        _item = next;
        _preview = next.caption.isNotEmpty;
      }
    });
    if (next != null && next.caption.isEmpty && _visible) {
      Navigator.pop(context, next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    final item = _item;
    final preview = _preview;
    final review = _hasText && !preview;
    return AlertDialog(
      scrollable: true,
      title: Text(labels.telegramPhotoAlbum),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_item.title, style: Theme.of(context).textTheme.titleMedium),
          Text('${labels.settingsAccount} · ${_item.account}'),
          const Divider(),
          for (final fileName in _item.names) Text(fileName),
          const SizedBox(height: 10),
          Text(labels.telegramAlbumSelection),
          if (_preview) ...[
            const Divider(),
            Text(
              labels.uiCaption3428D9,
              style: Theme.of(context).textTheme.labelLarge,
            ),
            Text(_item.caption, key: const ValueKey('telegram-album-preview')),
          ] else if (widget.allowCaption)
            TextField(
              key: const ValueKey('telegram-album-caption'),
              controller: _text,
              enabled: !_checking,
              minLines: 1,
              maxLines: 4,
              maxLength: 4096,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: labels.uiCaption3428D9,
                errorText: _error,
                errorMaxLines: 3,
              ),
              onChanged: (value) {
                final present = value.trim().isNotEmpty;
                if (present == _hasText && _error == null) return;
                setState(() {
                  _hasText = present;
                  _error = null;
                });
              },
            ),
          if (_checking) const LinearProgressIndicator(),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            if (mounted && allContainingRoutesCurrent(context)) {
              Navigator.pop(context);
            }
          },
          child: Text(labels.actionCancel),
        ),
        if (_preview)
          TextButton(
            key: const ValueKey('telegram-album-edit'),
            onPressed: () {
              if (_visible) setState(() => _preview = false);
            },
            child: Text(labels.menuEdit),
          ),
        FilledButton(
          key: ValueKey(
            review ? 'telegram-album-review' : 'telegram-album-confirm',
          ),
          onPressed: _checking
              ? null
              : () {
                  // A retained Review callback must never become Send.
                  if (mounted &&
                      identical(item, _item) &&
                      preview == _preview &&
                      (preview || review == _text.text.trim().isNotEmpty)) {
                    _proceed();
                  }
                },
          child: Text(review ? labels.uiReviewE29A79 : labels.composerSend),
        ),
      ],
    );
  }
}

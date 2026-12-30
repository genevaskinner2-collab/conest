import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_models.dart';
import 'route_visibility.dart';

/// Explicit, single-view reveal. Keep hidden text out of the ordinary
/// composer, its drafts and all previews, even when editing a caption.
class TelegramSpoilerScreen extends StatefulWidget {
  const TelegramSpoilerScreen({
    super.key,
    required this.client,
    required this.message,
    required this.session,
    required this.current,
    required this.editing,
  });
  final TelegramClient client;
  final TgMessage message;
  final Listenable session;
  final bool Function() current;
  final bool editing;

  @override
  State<TelegramSpoilerScreen> createState() => _TelegramSpoilerScreenState();
}

class _TelegramSpoilerScreenState extends State<TelegramSpoilerScreen>
    with WidgetsBindingObserver {
  late final _spoilers = widget.message.content.spoilers!;
  late final List<String> _parts = widget.editing ? _spoilers.sections() : [];
  bool _retired = false;
  bool _saving = false;
  bool _failed = false;
  bool _blocked = false;

  bool get _visible =>
      mounted &&
      !_retired &&
      widget.current() &&
      allContainingRoutesCurrent(context) &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.session.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_visible) _retire();
  }

  void _changed() {
    if (mounted && !_retired && !widget.current()) setState(_retire);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && !_retired && state != AppLifecycleState.resumed) {
      setState(_retire);
    }
  }

  void _retire() {
    _retired = true;
    _parts.clear();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.session.removeListener(_changed);
    _retire();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !widget.editing || !_visible) return;
    final edit = _spoilers.edit(_parts);
    if (edit == null) {
      setState(() {
        _failed = true;
        _blocked = false;
      });
      return;
    }
    setState(() {
      _saving = true;
      _failed = false;
      _blocked = false;
    });
    try {
      final message = widget.message;
      await widget.client.edit(
        message.chatId,
        message.id,
        edit.text,
        spoilerEdit: edit,
        stillCurrent: () => _visible,
      );
      // A server update can replace the source row before the reply.
      if (mounted && allContainingRoutesCurrent(context)) {
        Navigator.of(context).pop();
      }
    } catch (error) {
      if (_visible) {
        setState(() {
          _saving = false;
          _failed = true;
          _blocked = error is TelegramFilterBlocked;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    if (!_visible) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(l10n.uiUnavailable2C9C1F)),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.editing ? l10n.telegramEditSpoiler : l10n.telegramShowSpoiler,
        ),
        actions: [
          if (widget.editing)
            IconButton(
              key: const ValueKey('telegram-spoiler-save'),
              onPressed: _saving ? null : _save,
              tooltip: l10n.actionSave,
              icon: const Icon(Icons.check),
            ),
        ],
      ),
      body: SafeArea(
        child: !widget.editing
            ? SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Text(_spoilers.original),
              )
            : Column(
                children: [
                  if (_failed)
                    Text(
                      _blocked
                          ? l10n.telegramFilterBlocked
                          : l10n.uiRetry9F5CD8,
                    ),
                  Expanded(
                    child: ListView.builder(
                      padding: const EdgeInsets.all(16),
                      itemCount: _parts.length,
                      itemBuilder: (_, i) {
                        if (_retired) return const SizedBox.shrink();
                        final hidden = i.isOdd;
                        return TextFormField(
                          key: ValueKey('telegram-spoiler-part-$i'),
                          initialValue: _parts[i],
                          enabled: !_saving,
                          maxLines: null,
                          autocorrect: false,
                          enableSuggestions: false,
                          enableIMEPersonalizedLearning: false,
                          decoration: InputDecoration(
                            labelText: hidden
                                ? l10n.telegramHiddenText
                                : l10n.telegramVisibleText,
                            prefixIcon: Icon(
                              hidden
                                  ? Icons.visibility_off_outlined
                                  : Icons.visibility_outlined,
                            ),
                          ),
                          onChanged: (value) {
                            if (!_retired && !_saving) _parts[i] = value;
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

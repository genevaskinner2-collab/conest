import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_forward.dart';
import '../telegram/telegram_models.dart';

/// The picker never sends. Only a separate confirmation grants one handoff.
Future<TelegramDestination?> chooseTelegramDestination(
  BuildContext context,
  TelegramForward action, {
  required bool Function() current,
}) async {
  final choices = action.destinations();
  final result = await showModalBottomSheet<TelegramDestination>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _Picker(action, choices),
  );
  if (!context.mounted || result == null || !current() || !result.current) {
    return null;
  }
  final agreed = await showDialog<bool>(
    context: context,
    builder: (context) => ListenableBuilder(
      listenable: action.client,
      builder: (context, _) {
        final l10n = l10nOf(context);
        return AlertDialog(
          title: Text(l10n.uiForwardMessage482959),
          content: result.current
              ? ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    result.id == null ? l10n.telegramSaved : result.title,
                  ),
                  subtitle: result.id == null ? null : Text('#${result.id}'),
                )
              : Text(l10n.telegramStaleTarget),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.actionCancel),
            ),
            FilledButton(
              key: const ValueKey('telegram-forward-confirm'),
              onPressed: result.current
                  ? () => Navigator.pop(context, true)
                  : null,
              child: Text(l10n.menuForward),
            ),
          ],
        );
      },
    ),
  );
  return agreed == true && context.mounted && current() && result.current
      ? result
      : null;
}

class _Picker extends StatefulWidget {
  const _Picker(this.action, this.choices);
  final TelegramForward action;
  final List<TelegramDestination> choices;
  @override
  State<_Picker> createState() => _PickerState();
}

class _PickerState extends State<_Picker> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    String label(TelegramDestination choice) =>
        choice.id == null ? l10n.telegramSaved : choice.title;
    final visible = _query.isEmpty
        ? widget.choices
        : widget.choices
              .where((row) => label(row).toLowerCase().contains(_query))
              .toList();
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: FractionallySizedBox(
        heightFactor: 0.85,
        child: ListenableBuilder(
          listenable: widget.action.client,
          builder: (context, _) {
            if (!widget.action.current) {
              return Center(child: Text(l10n.telegramStaleTarget));
            }
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: TextField(
                    key: const ValueKey('telegram-forward-search'),
                    onChanged: (value) =>
                        setState(() => _query = value.trim().toLowerCase()),
                    maxLength: maxTelegramNameChars,
                    decoration: InputDecoration(
                      hintText: l10n.searchChats,
                      counterText: '',
                      prefixIcon: const Icon(Icons.search),
                    ),
                  ),
                ),
                Expanded(
                  child: visible.isEmpty
                      ? Center(child: Text(l10n.uiNoChatsFoundC6BD82))
                      : ListView.builder(
                          itemCount: visible.length,
                          itemBuilder: (context, index) {
                            final choice = visible[index];
                            return ListTile(
                              key: ObjectKey(choice),
                              leading: Icon(switch (choice.kind) {
                                TgChatKind.saved => Icons.bookmark_outline,
                                TgChatKind.group => Icons.group_outlined,
                                _ => Icons.person_outline,
                              }),
                              title: Text(
                                label(choice),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: choice.id == null
                                  ? null
                                  : Text('#${choice.id}'),
                              enabled: choice.current,
                              onTap: () {
                                if (choice.current) {
                                  Navigator.pop(context, choice);
                                }
                              },
                            );
                          },
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

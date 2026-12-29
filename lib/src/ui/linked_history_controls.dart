import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../messenger_controller.dart';
import '../sync/sync_prefs.dart';
import 'route_visibility.dart';

class LinkedHistoryControls extends StatefulWidget {
  const LinkedHistoryControls(this.controller, {super.key});
  final MessengerController controller;

  @override
  State<LinkedHistoryControls> createState() => _LinkedHistoryControlsState();
}

class _LinkedHistoryControlsState extends State<LinkedHistoryControls> {
  Object? _turn;

  @override
  void didUpdateWidget(LinkedHistoryControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller)) _turn = null;
  }

  bool get _visible =>
      mounted &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      allContainingRoutesCurrent(context);

  void _close<T>(BuildContext dialog, [T? choice]) {
    if (dialog.mounted && ModalRoute.isCurrentOf(dialog) == true) {
      Navigator.pop<T>(dialog, choice);
    }
  }

  Future<void> _edit(
    MessengerController controller,
    LinkedHistoryEditor editor,
  ) async {
    if (_turn != null ||
        !_visible ||
        !identical(widget.controller, controller) ||
        !editor.current) {
      return;
    }
    final turn = Object();
    setState(() => _turn = turn);
    bool active() => identical(turn, _turn) && _visible && editor.current;
    final l = l10nOf(context);
    var days = editor.days;
    var saved = editor.savedAll;
    try {
      final source = editor.savedSource;
      final save = await showDialog<({int days, bool all, bool request})>(
        context: context,
        builder: (dialog) => StatefulBuilder(
          builder: (_, update) => AlertDialog(
            scrollable: true,
            title: Text(l.linkedHistory),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(l.linkedHistoryScope),
                const SizedBox(height: 12),
                SegmentedButton<int>(
                  key: const ValueKey('linked-history-days'),
                  showSelectedIcon: false,
                  segments: [
                    for (final n in const [7, 30])
                      ButtonSegment(
                        value: n,
                        label: Text(l.uiValueDaysEE919A(n)),
                      ),
                  ],
                  selected: {days},
                  onSelectionChanged: (choice) =>
                      update(() => days = choice.single),
                ),
                SwitchListTile(
                  key: const ValueKey('linked-history-saved'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.linkedHistorySaved),
                  value: saved,
                  onChanged: (value) => update(() => saved = value),
                ),
                if (source != null)
                  TextButton(
                    key: const ValueKey('linked-history-request'),
                    onPressed: days == editor.days && saved == editor.savedAll
                        ? () => _close(dialog, (
                            days: days,
                            all: saved,
                            request: true,
                          ))
                        : null,
                    child: Text(l.savedHistoryRequest),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => _close(dialog),
                child: Text(l.actionCancel),
              ),
              FilledButton(
                key: const ValueKey('linked-history-save'),
                onPressed: days == editor.days && saved == editor.savedAll
                    ? null
                    : () => _close(dialog, (
                        days: days,
                        all: saved,
                        request: false,
                      )),
                child: Text(l.actionSave),
              ),
            ],
          ),
        ),
      );
      if (save == null || !mounted || !active()) return;
      if (save.request) {
        final started = source?.start() == true;
        if (mounted && active()) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                started ? l.savedHistoryStarted : l.savedHistoryBusy,
              ),
            ),
          );
        }
        return;
      }
      final expands = editor.expands(save.days, save.all);
      if (expands) {
        final allowed = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            scrollable: true,
            title: Text(l.linkedHistoryExpand),
            content: Text(
              [
                l.uiValueDaysEE919A(save.days),
                if (save.all) l.linkedHistorySaved,
              ].join('\n'),
            ),
            actions: [
              TextButton(
                onPressed: () => _close(dialog),
                child: Text(l.actionCancel),
              ),
              FilledButton(
                key: const ValueKey('linked-history-allow'),
                onPressed: () => _close(dialog, true),
                child: Text(l.uiAllow3AD0E3),
              ),
            ],
          ),
        );
        if (allowed != true || !active()) return;
      }
      try {
        await editor.save(save.days, save.all, confirmed: expands);
      } catch (_) {
        if (mounted && active()) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(l.linkedHistoryFailed)));
        }
      }
    } finally {
      if (mounted && identical(turn, _turn)) setState(() => _turn = null);
    }
  }

  Future<void> _categories(
    MessengerController controller,
    LinkedHistoryEditor editor,
  ) async {
    if (_turn != null ||
        !_visible ||
        !identical(widget.controller, controller) ||
        !editor.categoriesCurrent) {
      return;
    }
    final turn = Object();
    setState(() => _turn = turn);
    bool active() =>
        identical(turn, _turn) && _visible && editor.categoriesCurrent;
    final l = l10nOf(context);
    final choices = Map.of(editor.categories);
    var preset = OwnDeviceSyncMode.custom;
    final shortcuts = {
      OwnDeviceSyncMode.full: l.contentRoutingEverything,
      OwnDeviceSyncMode.contactsOnly: editor.sharesSettings
          ? '${l.uiContactsB0DD61} · ${l.tabSettings}'
          : l.uiContactsB0DD61,
      OwnDeviceSyncMode.independent: l.autoMediaOff,
    };
    var days = editor.days;
    bool canEditDays() =>
        choices.containsValue(SyncAmount.recent) &&
        choices[SyncCategory.contacts] != SyncAmount.recent &&
        choices[SyncCategory.settings] != SyncAmount.recent;
    final labels = {
      SyncCategory.messages: l.contentClassText,
      SyncCategory.saved: l.uiSavedMessagesC0FA7E,
      SyncCategory.contacts: l.uiContactsB0DD61,
      if (editor.sharesSettings) SyncCategory.settings: l.tabSettings,
      SyncCategory.media: l.uiMEDIAB85FA2,
      SyncCategory.files: l.autoMediaFiles,
    };
    String amount(SyncAmount option) => switch (option) {
      SyncAmount.off => l.autoMediaOff,
      SyncAmount.recent => l.uiValueDaysEE919A(days),
      SyncAmount.all => l.circumventionAlways,
    };
    Set<SyncAmount> options(SyncCategory category) => {
      SyncAmount.off,
      if (category != SyncCategory.contacts &&
          category != SyncCategory.settings)
        SyncAmount.recent,
      if (category != SyncCategory.messages) SyncAmount.all,
      // Preserve a previously stored choice even on an earlier client.
      editor.categories[category]!,
    };
    try {
      final save = await showDialog<bool>(
        context: context,
        builder: (dialog) => StatefulBuilder(
          builder: (_, update) => AlertDialog(
            title: Text(l.devicesSyncSpeed),
            scrollable: true,
            content: SizedBox(
              width: 360,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final shortcut in shortcuts.entries)
                        ActionChip(
                          key: ValueKey('linked-preset-${shortcut.key.name}'),
                          label: Text(shortcut.value),
                          onPressed: () => update(() {
                            preset = shortcut.key;
                            choices.addAll(editor.presetChoices(preset));
                          }),
                        ),
                    ],
                  ),
                  if (canEditDays())
                    Row(
                      children: [
                        Expanded(child: Text(l.linkedHistory)),
                        const SizedBox(width: 8),
                        Flexible(
                          child: DropdownButton<int>(
                            key: const ValueKey('linked-categories-days'),
                            isExpanded: true,
                            value: days,
                            items: [
                              for (final period in {7, 30, editor.days})
                                DropdownMenuItem(
                                  value: period,
                                  child: Text(l.uiValueDaysEE919A(period)),
                                ),
                            ],
                            onChanged: (value) {
                              if (value != null) update(() => days = value);
                            },
                          ),
                        ),
                      ],
                    ),
                  for (final entry in labels.entries) ...[
                    if (entry.key == SyncCategory.media)
                      Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: Text(
                          l.autoMediaTitle,
                          style: Theme.of(dialog).textTheme.titleSmall,
                        ),
                      ),
                    Row(
                      children: [
                        Expanded(child: Text(entry.value)),
                        const SizedBox(width: 8),
                        Flexible(
                          child: DropdownButton<SyncAmount>(
                            key: ValueKey('linked-category-${entry.key.name}'),
                            isExpanded: true,
                            value: choices[entry.key],
                            items: [
                              for (final option in options(entry.key))
                                DropdownMenuItem(
                                  value: option,
                                  child: Text(amount(option)),
                                ),
                            ],
                            onChanged: (value) {
                              if (value != null) {
                                update(() {
                                  if (choices[entry.key] != value) {
                                    preset = OwnDeviceSyncMode.custom;
                                    choices[entry.key] = value;
                                  }
                                });
                              }
                            },
                          ),
                        ),
                      ],
                    ),
                  ],
                  Text(
                    l.devicesSyncMetered,
                    style: Theme.of(dialog).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => _close(dialog),
                child: Text(l.actionCancel),
              ),
              FilledButton(
                key: const ValueKey('linked-categories-save'),
                onPressed:
                    (canEditDays() && days != editor.days) ||
                    labels.keys.any(
                      (key) => editor.categories[key] != choices[key],
                    )
                    ? () => _close(dialog, true)
                    : null,
                child: Text(l.actionSave),
              ),
            ],
          ),
        ),
      );
      if (save != true || !mounted || !active()) return;
      final reviewed = Map<SyncCategory, SyncAmount>.unmodifiable(choices);
      final period = canEditDays() ? days : editor.days;
      final reviewedPreset = preset;
      final expanded = editor.expansions(reviewed, days: period);
      if (expanded == null) return;
      if (expanded.isNotEmpty) {
        final confirm = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: Text(l.devicesSyncSpeed),
            scrollable: true,
            content: Text(
              [
                for (final key in expanded)
                  '${labels[key]} · ${amount(reviewed[key]!)}',
              ].join('\n'),
            ),
            actions: [
              TextButton(
                onPressed: () => _close(dialog),
                child: Text(l.actionCancel),
              ),
              FilledButton(
                key: const ValueKey('linked-categories-allow'),
                onPressed: () => _close(dialog, true),
                child: Text(l.uiAllow3AD0E3),
              ),
            ],
          ),
        );
        if (confirm != true || !active()) return;
      }
      try {
        await editor.saveCategories(
          reviewed,
          days: period,
          preset: reviewedPreset,
          confirmed: expanded.isNotEmpty,
          visible: active,
        );
      } catch (_) {
        if (mounted && active()) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(l.uiSaveFailedValue534182(l.devicesSyncSpeed)),
            ),
          );
        }
      }
    } finally {
      if (mounted && identical(turn, _turn)) setState(() => _turn = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final editor = controller.linkedHistoryEditor;
    final categories = controller.linkedSyncEditor;
    if (categories == null) return const SizedBox.shrink();
    final l = l10nOf(context);
    return Wrap(
      children: [
        if (editor != null)
          TextButton.icon(
            key: const ValueKey('linked-history'),
            icon: const Icon(Icons.history),
            label: Text(l.linkedHistory),
            onPressed: _turn == null ? () => _edit(controller, editor) : null,
          ),
        TextButton.icon(
          key: const ValueKey('linked-categories'),
          icon: const Icon(Icons.tune),
          label: Text('${l.devicesSyncSpeed} · ${l.contentRoutingCustom}'),
          onPressed: _turn == null && categories.categoriesCurrent
              ? () => _categories(controller, categories)
              : null,
        ),
      ],
    );
  }
}

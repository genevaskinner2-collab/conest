import 'package:flutter/material.dart';

import '../adaptive_chat_dialog.dart';
import '../app_locales.dart';
import '../automatic_downloads.dart';
import '../messenger_controller.dart';

/// Device-local unmetered limits. A null policy is kept until explicit choice.
class AutomaticDownloadSettings extends StatefulWidget {
  const AutomaticDownloadSettings({
    super.key,
    required this.controller,
    this.toolbarColor,
  });
  final Color? toolbarColor;
  final MessengerController controller;

  static Future<void> show(
    BuildContext context,
    MessengerController controller, {
    Color? toolbarColor,
  }) => showDialog<void>(
    context: context,
    builder: (_) => AutomaticDownloadSettings(
      controller: controller,
      toolbarColor: toolbarColor,
    ),
  );

  @override
  State<AutomaticDownloadSettings> createState() =>
      _AutomaticDownloadSettingsState();
}

class _AutomaticDownloadSettingsState extends State<AutomaticDownloadSettings> {
  late final Object _profile = widget.controller.nostrSettingsOwner;
  bool _busy = false;
  bool get _current =>
      mounted && identical(_profile, widget.controller.nostrSettingsOwner);

  Future<void> _update(
    AutomaticDownloads Function(AutomaticDownloads) change,
  ) async {
    if (!_current || _busy) return;
    setState(() => _busy = true);
    try {
      final current =
          widget.controller.identity?.connectivity.automaticDownloads ??
          widget.controller.defaultAutomaticDownloads;
      if (!_current || widget.controller.identity == null) return;
      await widget.controller.updateAutomaticDownloads(change(current));
    } catch (_) {
      if (mounted && _current) {
        final l10n = l10nOf(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.uiSaveFailedValue534182(l10n.uiRetry9F5CD8)),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final policy = _current
        ? widget.controller.identity?.connectivity.automaticDownloads
        : null;
    const mib = 1024 * 1024;
    const sizes = [
      0,
      512 * 1024,
      1 * mib,
      3 * mib,
      5 * mib,
      8 * mib,
      10 * mib,
      15 * mib,
      20 * mib,
      50 * mib,
      100 * mib,
      200 * mib,
      500 * mib,
      1024 * mib,
      2048 * mib,
    ];
    String sizeLabel(int size) {
      if (size == 0) return l10n.autoMediaOff;
      if (size % mib == 0) return '${size ~/ mib} MiB';
      if (size % 1024 == 0) return '${size ~/ 1024} KiB';
      return '$size B';
    }

    String categoryLabel(DownloadCategory category) => switch (category) {
      DownloadCategory.photo => l10n.autoMediaPhotos,
      DownloadCategory.video => l10n.autoMediaVideos,
      DownloadCategory.voice => l10n.autoMediaVoice,
      DownloadCategory.music => l10n.autoMediaMusic,
      DownloadCategory.file => l10n.autoMediaFiles,
    };
    final theme = Theme.of(context);
    final classic = widget.toolbarColor != null;
    final width = MediaQuery.sizeOf(context).width;
    final fullscreen = classic && width < 700;
    final compact =
        width >= (fullscreen ? 360 : 505) &&
        MediaQuery.textScalerOf(context).scale(16) <= 18;
    final accent = classic
        ? theme.textButtonTheme.style?.foregroundColor?.resolve({}) ??
              theme.colorScheme.primary
        : theme.colorScheme.primary;
    final heading = theme.textTheme.titleSmall?.copyWith(
      color: accent,
      letterSpacing: 0,
    );
    Widget categoryCell(DownloadCategory category) {
      final label = Text(categoryLabel(category));
      if (!classic || !compact) return label;
      final icon = switch (category) {
        DownloadCategory.photo => Icons.image_outlined,
        DownloadCategory.video => Icons.play_circle_outline,
        DownloadCategory.voice => Icons.mic_none,
        DownloadCategory.music => Icons.music_note_outlined,
        DownloadCategory.file => Icons.insert_drive_file_outlined,
      };
      return Row(
        children: [
          Icon(icon, size: 21, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(child: label),
        ],
      );
    }

    Widget limit(DownloadCategory category, bool group) {
      final current = policy!.limit(category, group: group);
      final active = !_busy && policy.enabled && _current;
      final label = group ? l10n.autoMediaGroups : l10n.autoMediaDirect;
      return PopupMenuButton<int>(
        key: ValueKey(
          'auto-media-${group ? 'group' : 'direct'}-${category.name}',
        ),
        tooltip: '$label · ${categoryLabel(category)}',
        enabled: active,
        initialValue: classic ? current : null,
        onSelected: (value) {
          if (value == current || !_current || _busy) return;
          // A menu can outlive a policy change in another settings surface.
          final live =
              widget.controller.identity?.connectivity.automaticDownloads;
          if (live == null ||
              !live.enabled ||
              live.limit(category, group: group) != current) {
            return;
          }
          _update((latest) => latest.withLimit(category, value, group: group));
        },
        itemBuilder: (_) => [
          for (final size in ({...sizes, current}.toList()..sort()))
            CheckedPopupMenuItem(
              value: size,
              checked: current == size,
              child: Text(sizeLabel(size)),
            ),
        ],
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Flexible(
                child: Text(
                  sizeLabel(current),
                  textAlign: TextAlign.end,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: active ? accent : theme.disabledColor,
                    fontWeight: classic ? FontWeight.w500 : null,
                    letterSpacing: classic ? 0 : null,
                  ),
                ),
              ),
              Icon(
                Icons.arrow_drop_down,
                size: 20,
                color: active ? accent : theme.disabledColor,
              ),
            ],
          ),
        ),
      );
    }

    Widget headingText(String value) =>
        Semantics(header: true, child: Text(value, style: heading));

    return AdaptiveChatDialog(
      fullscreenOnMobile: classic,
      fullscreenAppBar: fullscreen
          ? AppBar(
              backgroundColor: widget.toolbarColor,
              foregroundColor: theme.colorScheme.onSurface,
              surfaceTintColor: Colors.transparent,
              leading: BackButton(
                color: theme.colorScheme.onSurface,
                onPressed: () => Navigator.pop(context),
              ),
              title: Text(
                l10n.autoMediaTitle,
                style: TextStyle(color: theme.colorScheme.onSurface),
              ),
            )
          : null,
      backgroundColor: classic ? theme.colorScheme.surface : null,
      title: Text(l10n.autoMediaTitle),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (policy == null) ...[
                Text(l10n.autoMediaHelp),
                const SizedBox(height: 12),
                Text(l10n.autoMediaLegacy),
                const SizedBox(height: 12),
                FilledButton(
                  key: const ValueKey('auto-media-use-defaults'),
                  onPressed: !_current || _busy
                      ? null
                      : () => _update(
                          (_) => widget.controller.defaultAutomaticDownloads,
                        ),
                  child: Text(l10n.autoMediaUseDefaults),
                ),
              ] else ...[
                SwitchListTile.adaptive(
                  key: const ValueKey('auto-media-enabled'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(l10n.autoMediaUnmetered),
                  value: policy.enabled,
                  onChanged: _busy
                      ? null
                      : (value) =>
                            _update((latest) => latest.withEnabled(value)),
                ),
                Text(l10n.autoMediaLimitHelp, style: theme.textTheme.bodySmall),
                const SizedBox(height: 12),
                if (compact) ...[
                  Row(
                    children: [
                      const Spacer(flex: 4),
                      for (final label in [
                        l10n.autoMediaDirect,
                        l10n.autoMediaGroups,
                      ])
                        Expanded(
                          flex: 3,
                          child: Align(
                            alignment: AlignmentDirectional.centerEnd,
                            child: headingText(label),
                          ),
                        ),
                    ],
                  ),
                  const Divider(),
                  for (final category in DownloadCategory.values)
                    Row(
                      children: [
                        Expanded(flex: 4, child: categoryCell(category)),
                        for (final group in [false, true])
                          Expanded(flex: 3, child: limit(category, group)),
                      ],
                    ),
                ] else
                  for (final group in [false, true]) ...[
                    headingText(
                      group ? l10n.autoMediaGroups : l10n.autoMediaDirect,
                    ),
                    for (final category in DownloadCategory.values)
                      Row(
                        children: [
                          Expanded(child: Text(categoryLabel(category))),
                          Expanded(child: limit(category, group)),
                        ],
                      ),
                    const Divider(),
                  ],
                if (compact && classic) const Divider(height: 24),
                const SizedBox(height: 8),
                Text(l10n.autoMediaHelp, style: theme.textTheme.bodySmall),
                const SizedBox(height: 8),
                Text(
                  l10n.autoMediaLocalGroups,
                  style: theme.textTheme.bodySmall,
                ),
                TextButton(
                  key: const ValueKey('auto-media-reset'),
                  onPressed: _busy
                      ? null
                      : () => _update(
                          (_) => widget.controller.defaultAutomaticDownloads,
                        ),
                  child: Text(l10n.autoMediaReset),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (!fullscreen)
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.actionClose),
          ),
      ],
    );
  }
}

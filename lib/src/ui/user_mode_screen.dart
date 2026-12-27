import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../app_locales.dart';
import '../messenger_controller.dart';
import '../models.dart';
import '../connection_setup.dart';
import 'internet_transports.dart';
import 'setup_routes.dart';

enum _Step { choose, guided, manual, automatic, modes }

/// Optional route setup after a new profile has chosen its name.
class UserModeScreen extends StatefulWidget {
  const UserModeScreen({super.key, required this.controller});

  final MessengerController controller;

  @override
  State<UserModeScreen> createState() => _UserModeScreenState();
}

class _UserModeScreenState extends State<UserModeScreen> {
  _Step _step = _Step.choose;
  late final Object _owner = widget.controller.nostrSettingsOwner;

  bool get _current =>
      mounted && identical(_owner, widget.controller.nostrSettingsOwner);
  UserMode _mode = UserMode.normal;
  bool _showRoutes = false;
  bool _saving = false;

  void _automatic({required bool background}) {
    if (_saving || !_current) return;
    final setup = ConnectionSetup.forProfile(widget.controller);
    setup.start(
      automaticRoutes,
      background: background,
      solve: setupSolver(context, setup),
    );
    if (background) {
      _finish();
    } else {
      setState(() => _step = _Step.automatic);
    }
  }

  Future<void> _finish() async {
    if (_saving || !_current) return;
    setState(() => _saving = true);
    try {
      await widget.controller.setUserMode(_mode);
    } catch (_) {
      if (mounted && _current) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10nOf(context).settingsActionFailed)),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = l10nOf(context);
    return Scaffold(
      bottomNavigationBar: _step == _Step.automatic
          ? SafeArea(
              top: false,
              minimum: const EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: Center(
                heightFactor: 1,
                child: SizedBox(
                  width: 512,
                  child: FilledButton(
                    key: const ValueKey('setup-open-chats'),
                    onPressed: _saving ? null : _finish,
                    child: Text(l10n.setupChats),
                  ),
                ),
              ),
            )
          : null,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              key: ValueKey((_step, _showRoutes)),
              shrinkWrap: !_showRoutes && _step == _Step.choose,
              padding: const EdgeInsets.all(24),
              children: _showRoutes
                  ? [
                      TransportsStep(
                        controller: widget.controller,
                        onBack: () => setState(() => _showRoutes = false),
                        onDone: _finish,
                      ),
                    ]
                  : switch (_step) {
                      _Step.modes => [
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: BackButton(
                            onPressed: () =>
                                setState(() => _step = _Step.choose),
                          ),
                        ),
                        ..._modes(theme, l10n),
                      ],
                      _Step.choose => [
                        Semantics(
                          header: true,
                          child: Text(
                            l10n.setupConnect,
                            textAlign: TextAlign.center,
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0,
                            ),
                          ),
                        ),
                        const SizedBox(height: 24),
                        Material(
                          color: theme.colorScheme.surface,
                          borderRadius: BorderRadius.circular(12),
                          clipBehavior: Clip.antiAlias,
                          child: Column(
                            children: [
                              _choice(
                                'setup-automatic',
                                Icons.bolt_rounded,
                                l10n.uiAutomaticAC9041,
                                l10n.setupAutoHelp,
                                () => _automatic(background: false),
                                recommended: true,
                              ),
                              const Divider(height: 1),
                              _choice(
                                'setup-guided',
                                Icons.explore_outlined,
                                l10n.setupGuided,
                                l10n.setupGuidedHint,
                                () => setState(() => _step = _Step.guided),
                              ),
                              const Divider(height: 1),
                              _choice(
                                'setup-manual',
                                Icons.tune,
                                l10n.setupManual,
                                l10n.setupManualHint,
                                () => setState(() => _step = _Step.manual),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                        OutlinedButton(
                          key: const ValueKey('setup-skip'),
                          onPressed: _saving
                              ? null
                              : () => _automatic(background: true),
                          child: Text(
                            l10n.setupSkip,
                            textAlign: TextAlign.center,
                          ),
                        ),
                        TextButton(
                          key: const ValueKey('setup-modes'),
                          onPressed: _saving
                              ? null
                              : () => setState(() => _step = _Step.modes),
                          child: Text(l10n.modeChooseTitle),
                        ),
                      ],
                      _Step.automatic => [
                        SetupReport(
                          controller: widget.controller,
                          setup: ConnectionSetup.forProfile(widget.controller),
                        ),
                      ],
                      _Step.guided || _Step.manual => [
                        RouteChoices(
                          controller: widget.controller,
                          guided: _step == _Step.guided,
                          onDone: _finish,
                          onBack: () => setState(() => _step = _Step.choose),
                        ),
                      ],
                    },
            ),
          ),
        ),
      ),
    );
  }

  Widget _choice(
    String key,
    IconData icon,
    String title,
    String description,
    VoidCallback choose, {
    bool recommended = false,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final roomy =
        MediaQuery.sizeOf(context).width >= 360 &&
        MediaQuery.textScalerOf(context).scale(16) <= 20;
    return ListTile(
      key: ValueKey(key),
      contentPadding: EdgeInsets.symmetric(
        horizontal: roomy ? 12 : 4,
        vertical: 8,
      ),
      tileColor: recommended ? colors.primary.withValues(alpha: 0.09) : null,
      leading: CircleAvatar(
        radius: 18,
        backgroundColor: recommended
            ? colors.primary
            : colors.onSurface.withValues(alpha: 0.07),
        foregroundColor: recommended
            ? colors.onPrimary
            : colors.onSurfaceVariant,
        child: Icon(icon, size: 21),
      ),
      title: Text(
        title,
        style: theme.textTheme.titleMedium?.copyWith(
          letterSpacing: 0,
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Text(description),
      ),
      trailing: roomy ? const Icon(Icons.chevron_right, size: 20) : null,
      onTap: _saving ? null : choose,
    );
  }

  List<Widget> _modes(ThemeData theme, AppLocalizations l10n) => [
    Text(l10n.modeChooseTitle, style: theme.textTheme.headlineSmall),
    const SizedBox(height: 8),
    Text(l10n.modeChangeLater, style: theme.textTheme.bodyMedium),
    const SizedBox(height: 20),
    for (final mode in UserMode.values)
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: _ModeCard(
          mode: mode,
          selected: _mode == mode,
          onTap: () => setState(() => _mode = mode),
        ),
      ),
    const SizedBox(height: 12),
    FilledButton(
      key: const ValueKey('user-mode-continue'),
      onPressed: _saving ? null : () => setState(() => _showRoutes = true),
      child: Text(l10n.actionContinue),
    ),
  ];
}

class _ModeCard extends StatelessWidget {
  const _ModeCard({
    required this.mode,
    required this.selected,
    required this.onTap,
  });

  final UserMode mode;
  final bool selected;
  final VoidCallback onTap;

  static String title(AppLocalizations l10n, UserMode mode) => switch (mode) {
    UserMode.minimal => l10n.modeSimple,
    UserMode.normal => l10n.modeStandard,
    UserMode.advanced => l10n.modeAdvanced,
  };

  static String description(AppLocalizations l10n, UserMode mode) =>
      switch (mode) {
        UserMode.minimal => l10n.modeSimpleDescription,
        UserMode.normal => l10n.modeStandardDescription,
        UserMode.advanced => l10n.modeAdvancedDescription,
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = l10nOf(context);
    return Card(
      key: ValueKey('user-mode-${mode.name}'),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected
              ? theme.colorScheme.primary
              : theme.colorScheme.outlineVariant,
          width: selected ? 2 : 1,
        ),
      ),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(
                selected ? Icons.radio_button_checked : Icons.radio_button_off,
                color: selected ? theme.colorScheme.primary : null,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title(l10n, mode), style: theme.textTheme.titleMedium),
                    const SizedBox(height: 4),
                    Text(description(l10n, mode)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The mode picker in Settings.
class UserModeSelector extends StatelessWidget {
  const UserModeSelector({super.key, required this.controller});

  final MessengerController controller;

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    return SegmentedButton<UserMode>(
      key: const ValueKey('user-mode-selector'),
      segments: [
        for (final mode in UserMode.values)
          ButtonSegment(value: mode, label: Text(_ModeCard.title(l10n, mode))),
      ],
      selected: {controller.userMode},
      onSelectionChanged: (selection) =>
          controller.setUserMode(selection.single),
    );
  }
}

/// The language picker in Settings, with a note when the language was
/// translated with AI.
class LanguageSelector extends StatelessWidget {
  const LanguageSelector({
    super.key,
    required this.controller,
    required this.languages,
    required this.aiTranslated,
  });

  final MessengerController controller;

  /// Language codes and their own names.
  final Map<String, String> languages;
  final Set<String> aiTranslated;

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    final shown = Localizations.localeOf(context).languageCode;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DropdownButtonFormField<String?>(
          isExpanded: true,
          key: const ValueKey('language-selector'),
          initialValue: controller.localeCode,
          decoration: InputDecoration(labelText: l10n.settingsLanguage),
          items: [
            DropdownMenuItem(
              value: null,
              child: Text(l10n.settingsLanguageSystem),
            ),
            for (final MapEntry(key: code, value: name) in languages.entries)
              DropdownMenuItem(value: code, child: Text(name)),
          ],
          onChanged: controller.setLocaleCode,
        ),
        if (aiTranslated.contains(shown))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              l10n.settingsAiTranslated,
              key: const ValueKey('ai-translated-note'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
      ],
    );
  }
}

import 'package:flutter/material.dart';

import '../discord/discord_bot_install.dart';

/// The host supplies translated labels when it opts into this panel.
typedef DiscordInstallLabels = ({
  String application,
  String channel,
  String viewChannel,
  String sendMessages,
  String readHistory,
  String openInvite,
  String confirm,
  String cancel,
  String rejected,
  String failed,
  String complete,
});

/// An explicit preview and confirmation, separate from account sign-in.
/// The host owns the attempt and must create a new one if the target changes.
class DiscordBotInstallPanel extends StatefulWidget {
  const DiscordBotInstallPanel({
    super.key,
    required this.install,
    required this.labels,
    required this.onConfirmed,
    required this.onCancel,
  });

  final DiscordBotInstall install;
  final DiscordInstallLabels labels;
  final VoidCallback onConfirmed;
  final VoidCallback onCancel;

  @override
  State<DiscordBotInstallPanel> createState() => _DiscordBotInstallPanelState();
}

class _DiscordBotInstallPanelState extends State<DiscordBotInstallPanel> {
  @override
  void didUpdateWidget(DiscordBotInstallPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.install != widget.install) oldWidget.install.cancel();
  }

  @override
  void dispose() {
    widget.install.cancel();
    super.dispose();
  }

  Future<void> _advance() async {
    final attempt = widget.install;
    final opening = attempt.state == DiscordInstallState.preview;
    final result = opening
        ? attempt.open().then((_) => false)
        : attempt.confirm();
    setState(() {});
    final confirmed = await result;
    if (!mounted || attempt != widget.install) return;
    setState(() {});
    if (confirmed) widget.onConfirmed();
  }

  @override
  Widget build(BuildContext context) {
    final install = widget.install;
    final labels = widget.labels;
    final state = install.state;
    final status = switch (state) {
      DiscordInstallState.rejected => labels.rejected,
      DiscordInstallState.failed => labels.failed,
      DiscordInstallState.complete => labels.complete,
      _ => null,
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${labels.application} ${install.applicationId}'),
        Text('${labels.channel} ${install.channelId}'),
        Text(labels.viewChannel),
        Text(labels.sendMessages),
        Text(labels.readHistory),
        if (status != null) Semantics(liveRegion: true, child: Text(status)),
        if (state == DiscordInstallState.opening ||
            state == DiscordInstallState.checking)
          const LinearProgressIndicator(),
        Wrap(
          children: [
            if (state == DiscordInstallState.preview)
              FilledButton(onPressed: _advance, child: Text(labels.openInvite)),
            if (state == DiscordInstallState.awaitingConfirmation)
              FilledButton(onPressed: _advance, child: Text(labels.confirm)),
            if (state != DiscordInstallState.complete &&
                state != DiscordInstallState.cancelled)
              TextButton(
                onPressed: () {
                  setState(install.cancel);
                  widget.onCancel();
                },
                child: Text(labels.cancel),
              ),
          ],
        ),
      ],
    );
  }
}

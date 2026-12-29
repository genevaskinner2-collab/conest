import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_client.dart';
import '../telegram/telegram_delivery.dart';
import '../telegram/telegram_poll.dart';
import 'route_visibility.dart';

String telegramPollLabel(BuildContext context, TelegramPoll poll) {
  final l10n = l10nOf(context);
  if (poll.quiz) return l10n.telegramQuiz;
  return poll.anonymous ? l10n.telegramAnonymousPoll : l10n.telegramPublicPoll;
}

class TelegramPollDialog extends StatefulWidget {
  const TelegramPollDialog({
    super.key,
    required this.ballot,
    required this.session,
    required this.current,
  });

  final TelegramBallot ballot;
  final Listenable session;
  final bool Function() current;

  @override
  State<TelegramPollDialog> createState() => _TelegramPollDialogState();
}

class _TelegramPollDialogState extends State<TelegramPollDialog> {
  int? _choice;
  bool _sending = false;
  TelegramDelivery? _result;

  bool get _visible =>
      mounted &&
      widget.current() &&
      allContainingRoutesCurrent(context) &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  bool get _locked =>
      _sending ||
      _result == TelegramDelivery.sent ||
      _result == TelegramDelivery.pending;

  Future<void> _submit(int choice) async {
    if (!_visible || _locked || _choice != choice) return;
    setState(() {
      _sending = true;
      _result = null;
    });
    final result = await widget.ballot.submit(
      choice,
      stillCurrent: () => _visible && _choice == choice,
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      _result = result;
    });
  }

  Widget _option(TelegramPollOption option, bool enabled) {
    final selected = enabled && _choice == option.index;
    final icon = switch ((option.chosen, option.pending)) {
      (true, _) => Icons.check_circle,
      (_, true) => Icons.schedule,
      _ when !enabled => null,
      _ => selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
    };
    void choose() {
      if (!_visible || _locked || widget.ballot.current?.answerable != true) {
        return;
      }
      setState(() {
        _choice = option.index;
        _result = null;
      });
    }

    return ListTile(
      key: ValueKey('telegram-option-${option.index}'),
      contentPadding: EdgeInsets.zero,
      title: Text(option.text),
      leading: icon == null ? null : Icon(icon),
      selected: selected || option.chosen,
      trailing: option.percentage == null
          ? null
          : Text('${option.percentage}%'),
      onTap: enabled ? choose : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = l10nOf(context);
    return ListenableBuilder(
      listenable: widget.session,
      builder: (context, _) {
        final poll = widget.current() ? widget.ballot.current : null;
        final canChoose = poll?.answerable == true && !_locked;
        final selected = _choice;
        return AlertDialog(
          scrollable: true,
          title: Text(
            poll == null
                ? l10n.uiUnavailable2C9C1F
                : telegramPollLabel(context, poll),
          ),
          content: poll == null
              ? null
              : SizedBox(
                  width: 400,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        poll.question,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      if (poll.description.isNotEmpty) Text(poll.description),
                      for (final option in poll.options)
                        _option(option, canChoose),
                      if (_result != null || _sending)
                        Text(switch (_result) {
                          TelegramDelivery.sent => l10n.uiSent27E770,
                          TelegramDelivery.failed => l10n.uiNotSentBE2B9D,
                          _ => l10n.deliveryPending,
                        })
                      else if (poll.expired)
                        Text(l10n.uiClosed88D86B)
                      else if (!poll.answerable)
                        Text(l10n.telegramPollReadOnly),
                    ],
                  ),
                ),
          actions: [
            TextButton(
              key: const ValueKey('telegram-poll-close'),
              onPressed: () {
                if (mounted && ModalRoute.of(context)?.isCurrent == true) {
                  Navigator.pop(context);
                }
              },
              child: Text(l10n.actionClose),
            ),
            if (canChoose)
              FilledButton(
                key: const ValueKey('telegram-poll-confirm'),
                onPressed: selected == null ? null : () => _submit(selected),
                child: Text(l10n.uiVote64F872),
              ),
          ],
        );
      },
    );
  }
}

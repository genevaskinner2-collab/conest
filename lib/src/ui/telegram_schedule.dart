import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../telegram/telegram_schedule.dart';
import 'route_visibility.dart';

Future<DateTime?> pickTelegramTime(
  BuildContext context,
  bool Function() current, {
  DateTime? previous,
}) async {
  final now = DateTime.now();
  final limit = now.add(const Duration(days: 365));
  final initial =
      previous != null && previous.isAfter(now) && !previous.isAfter(limit)
      ? previous
      : null;
  final date = await showDatePicker(
    context: context,
    initialDate: initial ?? now,
    firstDate: now,
    lastDate: limit,
  );
  if (!context.mounted || date == null || !current()) return null;
  final time = await showTimePicker(
    context: context,
    initialTime: TimeOfDay.fromDateTime(
      initial ?? now.add(const Duration(hours: 1)),
    ),
  );
  if (!context.mounted || time == null || !current()) return null;
  final target = DateTime(
    date.year,
    date.month,
    date.day,
    time.hour,
    time.minute,
  );
  // A skipped local time can normalize into a different hour or day.
  if (!DateUtils.isSameDay(target, date) ||
      target.hour != time.hour ||
      target.minute != time.minute ||
      !target.isAfter(DateTime.now())) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(l10nOf(context).telegramChooseFutureTime)),
    );
    return null;
  }
  return target;
}

class TelegramScheduleScreen extends StatefulWidget {
  const TelegramScheduleScreen({
    super.key,
    required this.schedule,
    required this.session,
    required this.current,
    this.canaryFeatures = false,
  });
  final TelegramSchedule schedule;
  final Listenable session;
  final bool Function() current;
  final bool canaryFeatures;
  @override
  State<TelegramScheduleScreen> createState() => _ScheduleScreenState();
}

// A second review of the same message must not revive the first confirmation.
final class _ScheduleReview {
  _ScheduleReview(this.row, this.action, [this.target]);
  final TelegramScheduledMessage row;
  final TelegramScheduleAction action;
  final DateTime? target;
}

class _ScheduleScreenState extends State<TelegramScheduleScreen> {
  List<TelegramScheduledMessage> _rows = const [];
  _ScheduleReview? _review;
  bool _busy = true;
  bool _retired = false;
  bool _failed = false;
  bool get _active =>
      mounted && !_retired && widget.current() && widget.schedule.current;
  bool get _visible {
    final state = WidgetsBinding.instance.lifecycleState;
    return _active &&
        (state == null || state == AppLifecycleState.resumed) &&
        allContainingRoutesCurrent(context);
  }

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_changed);
    _load();
  }

  @override
  void dispose() {
    widget.session.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted || _retired) return;
    if (!_active) {
      setState(() {
        _retired = true;
        _review = null;
        _rows = const [];
      });
    } else if (_review != null &&
        (!widget.schedule.chat.canPost ||
            _review!.action == TelegramScheduleAction.cancelSending &&
                !widget.schedule.canCancelSending(_review!.row))) {
      setState(() => _review = null);
    }
  }

  Future<void> _load() async {
    if (!_active) return;
    setState(() {
      _busy = true;
      _review = null;
      _failed = false;
    });
    try {
      final rows = await widget.schedule.load();
      if (_active) setState(() => _rows = rows);
    } catch (_) {
      if (_active) setState(() => _failed = true);
    } finally {
      if (_active) setState(() => _busy = false);
    }
  }

  Future<void> _choose(
    TelegramScheduledMessage selected, {
    TelegramScheduleAction action = TelegramScheduleAction.reschedule,
  }) async {
    bool valid() =>
        _visible &&
        !_busy &&
        _review == null &&
        selected.editable &&
        _rows.contains(selected) &&
        widget.schedule.chat.canPost;
    if (!valid()) return;
    if (action != TelegramScheduleAction.reschedule) {
      if (!widget.canaryFeatures ||
          (action == TelegramScheduleAction.sendNow
              ? !selected.canSendNow
              : !widget.schedule.canCancelSending(selected))) {
        return;
      }
      setState(() => _review = _ScheduleReview(selected, action));
      return;
    }
    final target = await pickTelegramTime(
      context,
      valid,
      previous: selected.time,
    );
    if (!valid() || target == null || target == selected.time) return;
    setState(() => _review = _ScheduleReview(selected, action, target));
  }

  Future<void> _confirm(_ScheduleReview review) async {
    final selected = review.row;
    final target = review.target;
    bool valid() =>
        _visible &&
        identical(_review, review) &&
        (target != null || widget.canaryFeatures);
    if (_busy || !valid()) return;
    setState(() => _busy = true);
    var result = TelegramScheduleResult.unavailable;
    try {
      result = switch (review.action) {
        TelegramScheduleAction.cancelSending =>
          await widget.schedule.cancelSending(selected, stillCurrent: valid),
        TelegramScheduleAction.sendNow => await widget.schedule.sendNow(
          selected,
          stillCurrent: valid,
        ),
        TelegramScheduleAction.reschedule =>
          await widget.schedule.reschedule(
                selected,
                target!,
                stillCurrent: valid,
              )
              ? TelegramScheduleResult.accepted
              : TelegramScheduleResult.unavailable,
      };
    } catch (_) {
      // The confirmation is spent even if the permission check failed.
    }
    if (!mounted || !_active) return;
    if (_visible) {
      final labels = l10nOf(context);
      final status = switch (result) {
        TelegramScheduleResult.unavailable => labels.telegramStaleTarget,
        TelegramScheduleResult.unconfirmed =>
          review.action == TelegramScheduleAction.cancelSending
              ? labels.telegramJoinUnknown
              : labels.telegramPollUnconfirmed,
        TelegramScheduleResult.accepted =>
          target == null
              ? null
              : labels.uiMessageScheduledForValueD2D788(_time(target)),
      };
      if (status != null) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(status)));
      }
    }
    await _load();
  }

  String _time(DateTime date) {
    final labels = MaterialLocalizations.of(context);
    return '${labels.formatMediumDate(date)} · ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(date), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context))}';
  }

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    final review = _review;
    final target = review?.target;
    final cancelling = review?.action == TelegramScheduleAction.cancelSending;
    final action = switch (review?.action) {
      TelegramScheduleAction.cancelSending => labels.menuCancelSending,
      TelegramScheduleAction.sendNow => labels.uiSendNowDAE330,
      TelegramScheduleAction.reschedule => labels.uiReschedule34B2DC,
      null => '',
    };
    final active = _active;
    return Scaffold(
      appBar: AppBar(
        title: Text(labels.uiScheduledMessages98CEF4),
        actions: [
          if (active && review == null)
            IconButton(
              tooltip: MaterialLocalizations.of(
                context,
              ).refreshIndicatorSemanticLabel,
              icon: const Icon(Icons.refresh),
              onPressed: _busy ? null : _load,
            ),
        ],
      ),
      body: SafeArea(
        child: !active
            ? Center(child: Text(labels.telegramStaleTarget))
            : _busy
            ? const Center(child: CircularProgressIndicator())
            : _failed
            ? Center(
                child: TextButton(
                  onPressed: _load,
                  child: Text(labels.uiRetry9F5CD8),
                ),
              )
            : review != null
            ? ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  Text(
                    widget.schedule.chat.title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  Text(review.row.message.content.text),
                  const SizedBox(height: 16),
                  Text(
                    '${_time(review.row.time!)} → ${target == null ? action : _time(target)}',
                  ),
                  const SizedBox(height: 16),
                  OverflowBar(
                    children: [
                      TextButton(
                        onPressed: () {
                          if (_visible &&
                              !_busy &&
                              identical(_review, review)) {
                            setState(() => _review = null);
                          }
                        },
                        child: Text(
                          cancelling ? labels.actionBack : labels.actionCancel,
                        ),
                      ),
                      FilledButton(
                        key: switch (review.action) {
                          TelegramScheduleAction.cancelSending =>
                            const ValueKey('telegram-confirm-cancel-scheduled'),
                          TelegramScheduleAction.sendNow => const ValueKey(
                            'telegram-confirm-send-now',
                          ),
                          TelegramScheduleAction.reschedule => const ValueKey(
                            'telegram-confirm-reschedule',
                          ),
                        },
                        onPressed: () => _confirm(review),
                        child: Text(action),
                      ),
                    ],
                  ),
                ],
              )
            : _rows.isEmpty
            ? Center(child: Text(labels.uiNoScheduledMessages1DDB60))
            : ListView.builder(
                itemCount: _rows.length,
                itemBuilder: (context, index) {
                  final row = _rows[index];
                  final content = row.message.content;
                  final time = row.time;
                  return ListTile(
                    key: ValueKey('telegram-scheduled-${row.message.id}'),
                    leading: Icon(row.repeats ? Icons.repeat : Icons.schedule),
                    title: Text(
                      content.text.isNotEmpty
                          ? content.text
                          : labels.uiScheduledAttachment08DB0E,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      time == null ? labels.uiOnlineC3E839 : _time(time),
                    ),
                    trailing: row.editable && widget.schedule.chat.canPost
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (widget.canaryFeatures && row.canSendNow)
                                IconButton(
                                  key: ValueKey(
                                    'telegram-scheduled-send-now-${row.message.id}',
                                  ),
                                  icon: const Icon(Icons.send_outlined),
                                  tooltip: labels.uiSendNowDAE330,
                                  onPressed: () => _choose(
                                    row,
                                    action: TelegramScheduleAction.sendNow,
                                  ),
                                ),
                              IconButton(
                                icon: const Icon(Icons.edit_calendar_outlined),
                                tooltip: labels.uiReschedule34B2DC,
                                onPressed: () => _choose(row),
                              ),
                              if (widget.canaryFeatures &&
                                  widget.schedule.canCancelSending(row))
                                IconButton(
                                  key: ValueKey(
                                    'telegram-scheduled-cancel-${row.message.id}',
                                  ),
                                  icon: const Icon(
                                    Icons.cancel_schedule_send_outlined,
                                  ),
                                  tooltip: labels.menuCancelSending,
                                  onPressed: () => _choose(
                                    row,
                                    action:
                                        TelegramScheduleAction.cancelSending,
                                  ),
                                ),
                            ],
                          )
                        : null,
                  );
                },
              ),
      ),
    );
  }
}

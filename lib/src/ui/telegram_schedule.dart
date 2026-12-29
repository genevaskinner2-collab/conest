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
  });
  final TelegramSchedule schedule;
  final Listenable session;
  final bool Function() current;
  @override
  State<TelegramScheduleScreen> createState() => _ScheduleScreenState();
}

class _ScheduleScreenState extends State<TelegramScheduleScreen> {
  List<TelegramScheduledMessage> _rows = const [];
  TelegramScheduledMessage? _review;
  DateTime? _target;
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
    } else if (!widget.schedule.chat.canPost && _review != null) {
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

  Future<void> _choose(TelegramScheduledMessage selected) async {
    bool valid() =>
        _visible &&
        !_busy &&
        selected.editable &&
        _rows.contains(selected) &&
        widget.schedule.chat.canPost;
    if (!valid()) return;
    final target = await pickTelegramTime(
      context,
      valid,
      previous: selected.time,
    );
    if (!valid() || target == null || target == selected.time) return;
    setState(() {
      _review = selected;
      _target = target;
    });
  }

  Future<void> _confirm(
    TelegramScheduledMessage selected,
    DateTime target,
  ) async {
    bool valid() =>
        _visible && identical(_review, selected) && _target == target;
    if (_busy || !valid()) return;
    setState(() => _busy = true);
    var sent = false;
    try {
      sent = await widget.schedule.reschedule(
        selected,
        target,
        stillCurrent: valid,
      );
    } catch (_) {
      // An uncertain reply consumes the confirmation. Fetch a new list.
    }
    if (!mounted || !_active) return;
    if (_visible) {
      final labels = l10nOf(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            sent
                ? labels.uiMessageScheduledForValueD2D788(_time(target))
                : labels.telegramStaleTarget,
          ),
        ),
      );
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
    final selected = _review;
    final target = _target;
    final active = _active;
    return Scaffold(
      appBar: AppBar(
        title: Text(labels.uiScheduledMessages98CEF4),
        actions: [
          if (active && selected == null)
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
            : selected != null && target != null
            ? ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  Text(
                    widget.schedule.chat.title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  Text(selected.message.content.text),
                  const SizedBox(height: 16),
                  Text('${_time(selected.time!)} → ${_time(target)}'),
                  const SizedBox(height: 16),
                  OverflowBar(
                    children: [
                      TextButton(
                        onPressed: () => setState(() => _review = null),
                        child: Text(labels.actionCancel),
                      ),
                      FilledButton(
                        key: const ValueKey('telegram-confirm-reschedule'),
                        onPressed: () => _confirm(selected, target),
                        child: Text(labels.uiReschedule34B2DC),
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
                        ? IconButton(
                            icon: const Icon(Icons.edit_calendar_outlined),
                            tooltip: labels.uiReschedule34B2DC,
                            onPressed: () => _choose(row),
                          )
                        : null,
                  );
                },
              ),
      ),
    );
  }
}

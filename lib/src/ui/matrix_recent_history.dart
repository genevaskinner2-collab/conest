import 'package:flutter/material.dart';

import '../matrix_service.dart';
import '../matrix_timeline.dart';
import 'route_visibility.dart';

class MatrixRecentHistoryDialog extends StatefulWidget {
  const MatrixRecentHistoryDialog({
    super.key,
    required this.client,
    required this.roomId,
    required this.membership,
    required this.current,
    required this.back,
  });

  final MatrixClientService client;
  final String roomId;
  final Object membership;
  final bool Function() current;
  final VoidCallback back;

  @override
  State<MatrixRecentHistoryDialog> createState() =>
      _MatrixRecentHistoryDialogState();
}

class _MatrixRecentHistoryDialogState extends State<MatrixRecentHistoryDialog> {
  MatrixRecentSnapshot? _snapshot;
  bool _busy = false;
  bool _confirm = false;
  bool? _cleared;

  bool get _current =>
      mounted &&
      widget.current() &&
      identical(
        widget.membership,
        widget.client.roomIncarnation(widget.roomId),
      );

  @override
  void initState() {
    super.initState();
    _read(initial: true);
  }

  Future<void> _read({bool initial = false}) async {
    if (!_current ||
        _busy ||
        !initial &&
            (!allContainingRoutesCurrent(context) ||
                !TickerMode.valuesOf(context).enabled)) {
      return;
    }
    _busy = true;
    _snapshot = null;
    _confirm = false;
    _cleared = null;
    if (!initial) setState(() {});
    try {
      final result = await widget.client.recentHistory(
        widget.roomId,
        widget.membership,
      );
      if (_current) _snapshot = result;
    } catch (_) {
      // Preserve the live room even if this device cannot read its cache.
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  bool get _visible =>
      _current &&
      !_busy &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  Future<void> _clear(MatrixRecentSnapshot reviewed) async {
    if (!_visible ||
        !_confirm ||
        !identical(reviewed, _snapshot) ||
        !reviewed.current) {
      return;
    }
    setState(() {
      _confirm = false;
      _busy = true;
      _snapshot = null;
    });
    try {
      await reviewed.clearCache();
      _cleared = true;
    } catch (_) {
      _cleared = false;
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Widget _message(MatrixRecentMessage message) {
    final local = message.timestamp.toLocal();
    final labels = MaterialLocalizations.of(context);
    final when =
        '${labels.formatShortDate(local)} · ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            message.sender,
            textDirection: TextDirection.ltr,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          Text(
            message.edited ? '$when · Edited' : when,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Text(switch (message.kind) {
            MatrixItemKind.redacted => 'Message removed',
            MatrixItemKind.undecryptable => 'Could not decrypt this message.',
            MatrixItemKind.image ||
            MatrixItemKind.file ||
            MatrixItemKind.audio ||
            MatrixItemKind.video =>
              message.body.isEmpty
                  ? 'Attachment'
                  : 'Attachment · ${message.body}',
            _ => message.body,
          }),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_current) return const SizedBox.shrink();
    final snapshot = _snapshot;
    if (_confirm && snapshot != null && snapshot.current) {
      return AlertDialog(
        title: const Text('Clear this room’s local history cache?'),
        content: Text(
          '${widget.roomId}\n\nMessages stay in the live room and on the server. Drafts and downloaded media stay on this device. Future syncs can cache new events.',
        ),
        scrollable: true,
        actions: [
          TextButton(
            onPressed: () {
              if (_visible) setState(() => _confirm = false);
            },
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('matrix-history-confirm-clear'),
            onPressed: () => _clear(snapshot),
            child: const Text('Clear cache'),
          ),
        ],
      );
    }
    final rows = snapshot?.messages ?? const <MatrixRecentMessage>[];
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 640),
        child: ListView.builder(
          key: ObjectKey(_snapshot),
          itemCount: rows.length + 1,
          padding: const EdgeInsets.all(16),
          itemBuilder: (context, index) {
            if (index > 0) return _message(rows[index - 1]);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    BackButton(onPressed: widget.back),
                    Expanded(
                      child: Text(
                        'Recent messages',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Refresh from local sync',
                      icon: const Icon(Icons.refresh),
                      onPressed: _busy ? null : _read,
                    ),
                  ],
                ),
                const Text(
                  'Read-only history from this device. New messages, edits and removals may be missing.',
                ),
                if (!_busy && snapshot != null && snapshot.current)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      key: const ValueKey('matrix-history-clear'),
                      onPressed: () {
                        if (_visible &&
                            identical(_snapshot, snapshot) &&
                            snapshot.current) {
                          setState(() => _confirm = true);
                        }
                      },
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('Clear local history cache…'),
                    ),
                  ),
                const Divider(height: 24),
                if (_busy)
                  const LinearProgressIndicator()
                else if (_cleared != null)
                  Text(
                    _cleared!
                        ? 'Local history cache cleared.'
                        : 'Could not confirm removal. Refresh to try again.',
                  )
                else if (snapshot == null)
                  const Text(
                    'Could not read local history. Refresh to try again.',
                  )
                else if (!snapshot.current)
                  const Text(
                    'The room changed. Refresh to see the latest synced messages.',
                  )
                else if (rows.isEmpty)
                  const Text('No recent synced messages are available here.'),
              ],
            );
          },
        ),
      ),
    );
  }
}

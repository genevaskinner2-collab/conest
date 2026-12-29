part of 'matrix_room_screen.dart';

/// Show only messages loaded for this membership. Opening a thread never
/// fetches media, unread history or a different account's timeline.
class _MatrixThreadScreen extends StatelessWidget {
  const _MatrixThreadScreen({
    required this.client,
    required this.timeline,
    required this.rootId,
    required this.current,
  });

  final MatrixClientService client;
  final MatrixTimeline timeline;
  final String rootId;
  final bool Function() current;

  void _respond(BuildContext context, MatrixThreadReply reply) {
    if (!context.mounted ||
        !current() ||
        !allContainingRoutesCurrent(context) ||
        !TickerMode.valuesOf(context).enabled ||
        !client.supportsThreads ||
        !reply.current(timeline)) {
      return;
    }
    Navigator.of(context).pop(reply);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: client,
    builder: (context, _) {
      final thread = current() ? timeline.thread(rootId) : null;
      if (thread == null) {
        return Scaffold(
          appBar: AppBar(),
          body: Center(child: Text(l10nOf(context).uiUnavailable2C9C1F)),
        );
      }
      final root = timeline[rootId];
      final canWrite =
          root != null && root.canStartThread && client.supportsThreads;
      final send = canWrite ? MatrixThreadReply.select(timeline, root) : null;
      final slots = thread.slots;
      return Scaffold(
        appBar: AppBar(title: const Text('Thread')),
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  root == null
                      ? 'Load earlier messages in the room to see the original.'
                      : root.canStartThread
                      ? _preview(root)
                      : 'Original message unavailable',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Text('Loaded replies · ${thread.count}'),
              Expanded(
                child: ListView.builder(
                  reverse: true,
                  itemCount: slots + (root?.canStartThread == true ? 1 : 0),
                  padding: const EdgeInsets.all(12),
                  itemBuilder: (context, index) {
                    if (!current()) return const SizedBox.shrink();
                    final original = index == slots;
                    final item = original ? root : thread.at(slots - 1 - index);
                    if (item == null || item.kind == MatrixItemKind.redacted) {
                      return const SizedBox.shrink();
                    }
                    final reply = canWrite && !original
                        ? MatrixThreadReply.select(timeline, item)
                        : null;
                    final quoted = item.replyToEventId == null
                        ? null
                        : timeline[item.replyToEventId!];
                    final local = item.timestamp.toLocal();
                    final labels = MaterialLocalizations.of(context);
                    return Card(
                      key: ObjectKey(item),
                      color: original
                          ? Theme.of(context).colorScheme.secondaryContainer
                          : null,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    item.sender,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleSmall,
                                  ),
                                ),
                                if (reply != null)
                                  IconButton(
                                    key: ValueKey(
                                      'matrix-thread-quote-${item.eventId}',
                                    ),
                                    tooltip: 'Reply in thread',
                                    onPressed: () => _respond(context, reply),
                                    icon: const Icon(Icons.reply),
                                  ),
                              ],
                            ),
                            if (quoted != null &&
                                (identical(quoted, root) &&
                                        quoted.canStartThread ||
                                    quoted.threadRoot == rootId))
                              Text(
                                '↳ ${_preview(quoted)}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            SelectableText(_preview(item)),
                            Text(
                              [
                                labels.formatMediumDate(local),
                                labels.formatTimeOfDay(
                                  TimeOfDay.fromDateTime(local),
                                ),
                                if (item.edited) l10nOf(context).uiEdited0E3C32,
                              ].join(' · '),
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (send != null)
                FilledButton.icon(
                  key: const ValueKey('matrix-thread-compose'),
                  onPressed: () => _respond(context, send),
                  icon: const Icon(Icons.forum_outlined),
                  label: const Text('Write in thread'),
                )
              else if (!client.supportsThreads)
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: Text('Update Conest to send messages in threads.'),
                ),
            ],
          ),
        ),
      );
    },
  );
}

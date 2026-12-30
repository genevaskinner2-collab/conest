import 'dart:async';

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../matrix_history_search.dart';
import '../matrix_service.dart';
import '../matrix_timeline.dart';
import 'route_visibility.dart';

typedef MatrixHistorySelection = ({MatrixHistoryMatch match, bool reply});

/// Local message search for a single membership. Older pages are requested
/// only on an explicit tap. Only an explicit selection returns to the room.
class MatrixHistoryScreen extends StatefulWidget {
  const MatrixHistoryScreen({
    super.key,
    required this.client,
    required this.roomId,
    required this.current,
  });

  final MatrixClientService client;
  final String roomId;
  final bool Function() current;

  @override
  State<MatrixHistoryScreen> createState() => _MatrixHistoryScreenState();
}

class _MatrixHistoryScreenState extends State<MatrixHistoryScreen> {
  final _query = TextEditingController();
  Timer? _timer;
  MatrixTimeline? _source;
  late (int, int, int, bool, String?) _observed;

  (int, int, int, bool, String?) _state(MatrixTimeline? timeline) => (
    timeline?.oldestPosition ?? 0,
    timeline?.newestPosition ?? -1,
    timeline?.searchRevision ?? 0,
    widget.client.hasOlder(widget.roomId),
    widget.client.room(widget.roomId)?.name,
  );
  MatrixHistorySearch? _results;
  MatrixHistoryMatch? _selected;
  MatrixHistoryFilter _filter = MatrixHistoryFilter.all;
  MatrixRoomPins? _pins;
  Object? _pinRevision;
  bool get _hasCriteria =>
      _filter != MatrixHistoryFilter.all || _query.text.trim().isNotEmpty;
  int _limit = 80;
  Object _generation = Object();
  bool _searching = false;
  bool _loading = false;
  bool _failed = false;
  bool get _current => mounted && widget.current();
  MatrixTimeline? get _timeline =>
      _current ? widget.client.loadedTimeline(widget.roomId) : null;
  bool get _visible =>
      _current &&
      allContainingRoutesCurrent(context) &&
      TickerMode.valuesOf(context).enabled &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);
  bool get _canSearch => _selected == null && _visible;

  @override
  void initState() {
    super.initState();
    _source = _timeline;
    _observed = _state(_source);
    widget.client.addListener(_changed);
  }

  @override
  void dispose() {
    widget.client.removeListener(_changed);
    _timer?.cancel();
    _pins?.close();
    _query.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    final timeline = _timeline;
    final observed = _state(timeline);
    final pinsChanged = !identical(_pins?.revision, _pinRevision);
    if (!pinsChanged && identical(timeline, _source) && _observed == observed) {
      return;
    }
    _observed = observed;
    if (pinsChanged) {
      _pinRevision = _pins?.revision;
      _selected = null;
      _results = null;
      _generation = Object();
      _timer?.cancel();
      _searching = false;
    }
    if (timeline == null || !identical(timeline, _source)) {
      _pins?.close();
      _pins = null;
      _pinRevision = null;
      _source = timeline;
      _selected = null;
      _results = null;
      _generation = Object();
      _timer?.cancel();
      _searching = false;
      _loading = false;
    } else if (_selected?.current(timeline) == false) {
      _selected = null;
    }
    if (timeline != null &&
        !_searching &&
        _hasCriteria &&
        _results?.upToDate != true) {
      _schedule();
    }
    setState(() {});
  }

  void _schedule({bool immediate = false, bool reset = false}) {
    _timer?.cancel();
    final generation = _generation = Object();
    if (reset) {
      _results = null;
      _selected = null;
      _limit = 80;
    }
    _failed = false;
    _searching = _hasCriteria && _timeline != null;
    if (!_searching) return;
    _timer = Timer(
      immediate ? Duration.zero : const Duration(milliseconds: 150),
      () {
        unawaited(_scan(generation));
      },
    );
  }

  Future<void> _scan(Object generation) async {
    final timeline = _timeline;
    if (timeline == null) return;
    bool current() =>
        identical(generation, _generation) && identical(_timeline, timeline);
    try {
      Set<String>? pinned;
      if (_filter == MatrixHistoryFilter.pinned) {
        final pins = _pins ??= widget.client.openRoomPins(widget.roomId);
        _pinRevision = pins.revision;
        pinned = await pins.read();
        if (!current()) return;
      }
      final result = await MatrixHistorySearch.scan(
        timeline,
        _query.text,
        previous: _results,
        filter: _filter,
        pinnedEventIds: pinned,
        limit: _limit,
        current: current,
        yieldFrame: () => WidgetsBinding.instance.endOfFrame,
      );
      if (!current()) return;
      setState(() {
        _searching = false;
        if (result != null) _results = result;
        if (result?.upToDate != true) _schedule();
      });
    } catch (_) {
      if (current()) {
        setState(() {
          _searching = false;
          _failed = true;
        });
      }
    }
  }

  Future<void> _older() async {
    if (!_canSearch || _loading || !widget.client.hasOlder(widget.roomId)) {
      return;
    }
    final before = _timeline;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      await widget.client.loadOlder(widget.roomId, limit: 50);
    } catch (_) {
      if (_current && identical(before, _timeline)) _failed = true;
    } finally {
      if (_current && identical(before, _timeline)) {
        setState(() => _loading = false);
      }
    }
  }

  void _choose(MatrixHistoryMatch hit, {required bool reply}) {
    final timeline = _timeline;
    if (_visible &&
        timeline != null &&
        identical(hit, _selected) &&
        hit.current(timeline)) {
      Navigator.of(context).pop((match: hit, reply: reply));
    }
  }

  Widget _filterChip(MatrixHistoryFilter filter, IconData icon, String name) {
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 8),
      child: ChoiceChip(
        key: ValueKey('matrix-history-${filter.name}'),
        avatar: Icon(icon, size: 18),
        label: Text(name),
        selected: _filter == filter,
        onSelected: (chosen) {
          if (!_canSearch) return;
          FocusScope.of(context).unfocus();
          setState(() {
            _filter = chosen ? filter : MatrixHistoryFilter.all;
            if (_filter != MatrixHistoryFilter.pinned) {
              _pins?.close();
              _pins = null;
              _pinRevision = null;
            }
            _schedule(immediate: true, reset: true);
          });
        },
      ),
    );
  }

  String _stamp(MatrixTimelineItem item) {
    final labels = MaterialLocalizations.of(context);
    final local = item.timestamp.toLocal();
    return '${labels.formatShortDate(local)} · ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
  }

  String _body(MatrixTimelineItem item) {
    final file = item.fileName;
    return file == null || file == item.body
        ? item.body
        : '${item.body}\n$file';
  }

  @override
  Widget build(BuildContext context) {
    final timeline = _timeline;
    if (timeline == null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(l10nOf(context).uiUnavailable2C9C1F)),
      );
    }
    final hit = _selected;
    final viewing = hit != null && hit.current(timeline);
    // Keep only the mounted search viewport while viewing a result. Back
    // can restore the same row without laying out all earlier matches.
    return Stack(
      fit: StackFit.expand,
      children: [
        Visibility(
          visible: !viewing,
          maintainState: true,
          child: _matches(timeline),
        ),
        if (viewing) _messageContext(timeline, hit),
      ],
    );
  }

  Widget _messageContext(MatrixTimeline timeline, MatrixHistoryMatch hit) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && _current && identical(hit, _selected)) {
          setState(() => _selected = null);
        }
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Message context')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              for (final item in hit.context(timeline))
                Card(
                  color: identical(item, hit.item)
                      ? Theme.of(context).colorScheme.secondaryContainer
                      : null,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(item.sender, textDirection: TextDirection.ltr),
                        Text(
                          _stamp(item),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 8),
                        if (identical(item, hit.item))
                          SelectableText(_body(item))
                        else
                          Text(
                            _body(item),
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                        if (identical(item, hit.item))
                          Wrap(
                            children: [
                              TextButton.icon(
                                key: const ValueKey('matrix-history-jump'),
                                onPressed: () => _choose(hit, reply: false),
                                icon: const Icon(Icons.chat_outlined),
                                label: const Text('Show in room'),
                              ),
                              TextButton.icon(
                                key: const ValueKey('matrix-history-reply'),
                                onPressed: () => _choose(hit, reply: true),
                                icon: const Icon(Icons.reply),
                                label: Text(
                                  item.threadRoot == null
                                      ? l10nOf(context).menuReply
                                      : widget.client.supportsThreads
                                      ? 'Reply in thread'
                                      : 'Reply in room',
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _matches(MatrixTimeline timeline) {
    // A changed message invalidates the old projection. Build visible rows
    // directly from an unchanged window, even when many pages are loaded.
    final results = _results?.contentCurrent == true ? _results : null;
    final count = results?.length ?? 0;
    final labels = l10nOf(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.client.room(widget.roomId)?.name ?? widget.roomId),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: TextField(
                key: const ValueKey('matrix-history-query'),
                controller: _query,
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.search,
                decoration: const InputDecoration(
                  labelText: 'Search messages, files or senders',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: (_) {
                  if (_canSearch) setState(() => _schedule(reset: true));
                },
                onSubmitted: (_) {
                  if (_canSearch) setState(() => _schedule(immediate: true));
                },
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  if (widget.client.supportsRoomPins)
                    _filterChip(
                      MatrixHistoryFilter.pinned,
                      Icons.push_pin_outlined,
                      'Pinned',
                    ),
                  _filterChip(
                    MatrixHistoryFilter.files,
                    Icons.insert_drive_file_outlined,
                    labels.autoMediaFiles,
                  ),
                  _filterChip(
                    MatrixHistoryFilter.photos,
                    Icons.photo_outlined,
                    labels.autoMediaPhotos,
                  ),
                  _filterChip(
                    MatrixHistoryFilter.videos,
                    Icons.movie_outlined,
                    labels.autoMediaVideos,
                  ),
                  _filterChip(
                    MatrixHistoryFilter.audio,
                    Icons.headphones,
                    '${labels.autoMediaMusic} / ${labels.voiceSettingsTitle}',
                  ),
                ],
              ),
            ),
            if (_searching || _loading) const LinearProgressIndicator(),
            if (_failed)
              const Text('Could not search this history. Try again.'),
            Expanded(
              child: ListView.builder(
                key: ValueKey((_filter, results?.query)),
                itemCount: count + 1,
                itemBuilder: (context, index) {
                  if (index == count) {
                    return Column(
                      children: [
                        if (!_searching && !_failed && count == 0)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 12,
                            ),
                            child: Text(
                              !_hasCriteria
                                  ? 'Search runs on this device using loaded messages.'
                                  : _filter == MatrixHistoryFilter.pinned
                                  ? 'No matching pins in loaded messages.'
                                  : 'No matches in loaded messages.',
                            ),
                          ),
                        if (results?.more == true)
                          TextButton(
                            onPressed: _searching
                                ? null
                                : () {
                                    if (!_canSearch ||
                                        !identical(results, _results)) {
                                      return;
                                    }
                                    setState(() {
                                      _limit += 80;
                                      _schedule(immediate: true);
                                    });
                                  },
                            child: const Text('More matches'),
                          )
                        else if (widget.client.hasOlder(widget.roomId))
                          TextButton(
                            key: const ValueKey('matrix-search-older'),
                            onPressed: _loading ? null : _older,
                            child: Text(
                              l10nOf(context).uiLoadEarlierMessages4AC08D,
                            ),
                          ),
                      ],
                    );
                  }
                  final row = results![index];
                  if (!row.current(timeline)) return const SizedBox.shrink();
                  final item = row.item;
                  return ListTile(
                    key: ValueKey(('matrix-history-hit', item.eventId)),
                    title: Text(
                      _body(item),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${item.sender} · ${_stamp(item)}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () {
                      if (!_canSearch ||
                          !identical(results, _results) ||
                          !identical(timeline, _timeline) ||
                          !row.current(timeline)) {
                        return;
                      }
                      FocusScope.of(context).unfocus();
                      setState(() => _selected = row);
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

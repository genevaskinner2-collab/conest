import 'dart:async';

import 'package:flutter/material.dart';
import 'app_locales.dart';
import 'chat_day_separator.dart';
import 'conversation_search.dart';
import 'history_index.dart';
import 'models.dart';

Future<ChatMessage?> showChatMessageSearch(
  BuildContext context,
  ChatMessageSearch search,
) {
  if (MediaQuery.sizeOf(context).width >= 820) {
    return showDialog<ChatMessage>(
      context: context,
      builder: (context) => Dialog(
        clipBehavior: Clip.antiAlias,
        child: SizedBox(width: 480, child: search),
      ),
    );
  }
  return showModalBottomSheet<ChatMessage>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => search,
  );
}

/// Searches messages already available to this conversation on this device.
class ChatMessageSearch extends StatefulWidget {
  const ChatMessageSearch({
    super.key,
    required this.messages,
    required this.changes,
    this.immutableHistory,
    this.loadOlder,
    this.searchRemote,
  });
  final List<ChatMessage> Function() messages;

  /// Identity of the immutable source for [messages]. Mutable caller lists
  /// and remote projections always perform the complete, yielding scan.
  final List<ChatMessage>? Function()? immutableHistory;
  final Listenable changes;
  final Future<void> Function()? loadOlder;
  final Future<List<ChatMessage>> Function(String query)? searchRemote;

  @override
  State<ChatMessageSearch> createState() => _ChatMessageSearchState();
}

class _ChatMessageSearchState extends State<ChatMessageSearch> {
  final _query = TextEditingController();
  final _focus = FocusNode();
  bool _loading = false;
  bool _searching = false;
  bool _scanning = false;
  String? _error;
  List<ChatMessage> _matches = const [];
  final _refinement = HistoryRefinement();
  List<String> _terms = const [];
  late RegExp _highlightPattern;
  int _searchGeneration = 0;
  int _scanGeneration = 0;
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    widget.changes.addListener(_refresh);
  }

  @override
  void didUpdateWidget(ChatMessageSearch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.changes != oldWidget.changes) {
      oldWidget.changes.removeListener(_refresh);
      widget.changes.addListener(_refresh);
    }
    if (widget.changes != oldWidget.changes ||
        widget.immutableHistory != oldWidget.immutableHistory) {
      _scanGeneration++;
      _refinement.clear();
      _matches = const [];
      _refresh();
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _refinement.clear();
    widget.changes.removeListener(_refresh);
    _focus.dispose();
    _query.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    final query = value.trim();
    final generation = ++_searchGeneration;
    _scanGeneration++;
    _searchDebounce?.cancel();
    _terms =
        query
            .toLowerCase()
            .split(RegExp(r'\s+'))
            .where((word) => word.isNotEmpty)
            .toSet()
            .toList()
          ..sort((a, b) => b.length.compareTo(a.length));
    final search = widget.searchRemote;
    setState(() {
      _matches = const [];
      _error = null;
      _searching = search != null && query.length >= 2;
      _scanning = _terms.isNotEmpty;
    });
    if (_terms.isEmpty) {
      _refinement.clear();
      return;
    }
    _highlightPattern = RegExp(
      _terms.map(RegExp.escape).join('|'),
      caseSensitive: false,
    );
    _searchDebounce = Timer(const Duration(milliseconds: 150), () async {
      _refresh();
      if (!_searching || search == null) return;
      try {
        final results = await search(query);
        if (!mounted || generation != _searchGeneration) return;
        // The group search also projects older hits into the timeline.
        unawaited(_scan(results));
      } catch (_) {
        if (!mounted || generation != _searchGeneration) return;
        _error = l10nOf(
          context,
        ).uiCouldNotLoadOlderGroup1A192E(l10nOf(context).actionSearch);
      } finally {
        if (mounted && generation == _searchGeneration) {
          setState(() => _searching = false);
        }
      }
    });
  }

  void _refresh() {
    if (_terms.isEmpty || (_searchDebounce?.isActive ?? false)) return;
    unawaited(_scan(const []));
  }

  // Local timelines are already ordered. Scan newest first and yield on long
  // histories, cancelling stale work immediately when the query changes.
  Future<void> _scan(List<ChatMessage> retained) async {
    final generation = ++_scanGeneration;
    final source = widget.searchRemote == null && retained.isEmpty
        ? widget.immutableHistory?.call()
        : null;
    if (widget.immutableHistory != null &&
        _matches.isNotEmpty &&
        !_refinement.sameSource(source)) {
      setState(() {
        _matches = const [];
        _scanning = true;
      });
    }
    final rows = widget.messages();
    final prior = _refinement.candidates(source, _terms);
    List<int>? positions = source == null ? null : [];
    final matches = <ChatMessage>[];
    final extra = {for (final message in retained) message.id: message};
    final budget = Stopwatch()..start();
    final count = prior?.length ?? rows.length;
    final scanner = ConversationSearch(_terms);
    final pending = <ChatMessage>[];
    int ordinal(int n) => prior == null ? rows.length - 1 - n : prior[n];
    try {
      for (var n = 0; n < count;) {
        final first = n;
        do {
          final message = rows[ordinal(n++)];
          pending.add(message);
          scanner.add(
            extra.remove(message.id) == null ? _searchable(message) : null,
          );
        } while (n < count &&
            !scanner.full &&
            budget.elapsedMicroseconds < 2500);
        final hits = scanner.take();
        for (var i = 0; i < pending.length; i++) {
          if ((hits & (1 << i)) == 0) continue;
          matches.add(pending[i]);
          positions?.add(ordinal(first + i));
          if (positions != null &&
              positions.length > HistoryRefinement.maxMatches) {
            positions = null;
          }
        }
        pending.clear();
        if (budget.elapsedMicroseconds >= 2500) {
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted || generation != _scanGeneration) return;
          budget.reset();
        }
      }
    } finally {
      scanner.dispose();
    }
    _refinement.remember(source, _terms, positions);
    setState(() {
      _matches = matches..addAll(extra.values);
      _scanning = false;
    });
  }

  String _searchable(ChatMessage message) {
    final file = message.groupFile?.fileName ?? message.attachment?.fileName;
    if (file == null) return message.body;
    if (message.body.isEmpty) return file;
    return '$file · ${message.body}';
  }

  Widget _highlight(BuildContext context, ChatMessage message) {
    final text = _searchable(message);
    final first = _highlightPattern.firstMatch(text)?.start ?? 0;
    var start = first < 48 ? 0 : first - 32;
    var end = (start + 320).clamp(0, text.length);
    // Keep surrogate pairs intact when cropping a long result.
    if (start > 0 && (text.codeUnitAt(start) & 0xfc00) == 0xdc00) start--;
    if (end < text.length && (text.codeUnitAt(end) & 0xfc00) == 0xdc00) end++;
    final value = text.substring(start, end);
    final spans = <TextSpan>[if (start > 0) const TextSpan(text: '…')];
    var offset = 0;
    final accent = Theme.of(context).colorScheme.primaryContainer;
    for (final hit in _highlightPattern.allMatches(value)) {
      if (offset < hit.start) {
        spans.add(TextSpan(text: value.substring(offset, hit.start)));
      }
      spans.add(
        TextSpan(
          text: hit.group(0),
          style: TextStyle(
            fontWeight: FontWeight.w600,
            backgroundColor: accent,
            color: Theme.of(context).colorScheme.onPrimaryContainer,
          ),
        ),
      );
      offset = hit.end;
    }
    if (offset < value.length) {
      spans.add(TextSpan(text: value.substring(offset)));
    }
    if (end < text.length) spans.add(const TextSpan(text: '…'));
    return Text.rich(
      TextSpan(children: spans),
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = l10nOf(context);
    final locale = MaterialLocalizations.of(context);
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * .7,
          child: Column(
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: strings.actionClose,
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.arrow_back),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _query,
                      focusNode: _focus,
                      autofocus: true,
                      textInputAction: TextInputAction.search,
                      maxLength: 256,
                      onChanged: _onQueryChanged,
                      onSubmitted: (_) {
                        if (_matches.isNotEmpty) {
                          Navigator.pop(context, _matches.first);
                        }
                      },
                      decoration: InputDecoration(
                        counterText: '',
                        hintText: strings.uiSearchMessagesABEA65,
                        hintMaxLines: 1,
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        suffixIcon: _query.text.isEmpty
                            ? null
                            : IconButton(
                                tooltip: strings.uiClearSearch67300D,
                                onPressed: () {
                                  _query.clear();
                                  _onQueryChanged('');
                                  _focus.requestFocus();
                                },
                                icon: const Icon(Icons.close),
                              ),
                      ),
                    ),
                  ),
                ],
              ),
              if (_searching || _scanning)
                const LinearProgressIndicator(minHeight: 2)
              else
                const Divider(height: 2),
              Expanded(
                child: ListView.builder(
                  key: ValueKey(_searchGeneration),
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  itemCount: _matches.length + 1,
                  itemBuilder: (context, index) {
                    if (index == 0) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 12,
                        ),
                        child: Text(
                          _error ??
                              (_terms.isEmpty
                                  ? '${strings.contentClassText} · ${strings.autoMediaFiles}'
                                  : '${strings.contentClassText} · ${locale.formatDecimal(_matches.length)}'),
                          style: theme.textTheme.labelLarge,
                        ),
                      );
                    }
                    final message = _matches[index - 1];
                    final date = message.createdAt.toLocal();
                    return ListTile(
                      key: ValueKey(message.id),
                      leading: Icon(
                        message.hasAttachment || message.groupFile != null
                            ? Icons.attach_file
                            : message.outbound
                            ? Icons.north_east
                            : Icons.south_west,
                        size: 20,
                      ),
                      title: _highlight(context, message),
                      subtitle: Text(
                        '${locale.formatShortDate(date)} · ${chatMessageTime(context, date)}',
                        style: theme.textTheme.bodySmall,
                      ),
                      onTap: () => Navigator.pop(context, message),
                    );
                  },
                ),
              ),
              if (widget.loadOlder != null)
                TextButton.icon(
                  icon: const Icon(Icons.history),
                  label: Text(
                    _loading
                        ? strings.uiLoadingHistory02CB12
                        : strings.uiLoadOlderMessages07471F,
                  ),
                  onPressed: _loading
                      ? null
                      : () async {
                          setState(() {
                            _loading = true;
                            _error = null;
                          });
                          try {
                            await widget.loadOlder!();
                            if (mounted) _refresh();
                          } catch (_) {
                            if (mounted) {
                              _error = strings.uiCouldNotLoadOlderGroup1A192E(
                                strings.uiLoadOlderMessages07471F,
                              );
                            }
                          } finally {
                            if (mounted) setState(() => _loading = false);
                          }
                        },
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The timeline draws one album bubble keyed by its newest member so
/// read receipts cover the whole album. Search and replies use the same key.
String? chatBubbleId(List<ChatMessage> messages, String id) {
  final index = messages.lastIndexWhere((message) => message.id == id);
  if (index < 0) return null;
  final message = messages[index];
  if (message.albumId == null) return id;
  var last = index;
  while (last + 1 < messages.length) {
    final next = messages[last + 1];
    if (next.albumId != message.albumId ||
        next.senderDeviceId != message.senderDeviceId) {
      break;
    }
    last++;
  }
  return messages[last].id;
}

/// Locates a lazily built, variable-height row by progressively seeking its
/// index. Each correction yields a frame; no history-wide widget build is needed.
Future<bool> revealChatMessage({
  required ScrollController scroll,
  required Map<String, GlobalKey> keys,
  required List<ChatMessage> messages,
  required String messageId,
  required bool Function() isCurrent,
}) async {
  // A mounted target needs no history-wide map.
  late final indices = {
    for (var i = 0; i < messages.length; i++)
      messages[i].id: messages.length - 1 - i,
  };
  for (var attempt = 0; attempt < 48 && isCurrent(); attempt++) {
    if (!scroll.hasClients) return false;
    final context = keys[messageId]?.currentContext;
    if (context != null && context.mounted) {
      await Scrollable.ensureVisible(
        context,
        alignment: .5,
        duration: const Duration(milliseconds: 180),
      );
      return isCurrent();
    }
    final target = indices[messageId];
    if (target == null) return false;
    final mountedRows = <int>[];
    for (final entry in keys.entries) {
      final index = indices[entry.key];
      if (index != null && entry.value.currentContext != null) {
        mountedRows.add(index);
      }
    }
    mountedRows.sort();
    final extent = scroll.position.maxScrollExtent;
    double next;
    if (mountedRows.isEmpty) {
      next = messages.length < 2 ? 0 : extent * target / (messages.length - 1);
    } else {
      final first = mountedRows.first;
      final last = mountedRows.last;
      final average = scroll.position.viewportDimension / (last - first + 1);
      final delta = target < first
          ? target - first
          : target > last
          ? target - last
          : target - (first + last) / 2;
      next = scroll.offset + delta * average.clamp(40.0, 240.0);
    }
    scroll.jumpTo(next.clamp(0.0, extent).toDouble());
    await WidgetsBinding.instance.endOfFrame;
  }
  return false;
}

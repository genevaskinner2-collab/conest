import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../models.dart';

/// Cache only the flags the selection toolbar needs. Dragging across a new
/// row should not walk a conversation's entire history to update its actions.
/// Actual copy, save, delete and forward use the current timeline in order.
class MessageSelection {
  final ids = <String>{};
  final _incoming = <String>{};
  final _attachments = <String, String>{};
  final _groupFiles = <String>{};

  bool get allOutbound => ids.isNotEmpty && _incoming.isEmpty;
  bool get hasGroupFiles => _groupFiles.isNotEmpty;
  Iterable<String> get attachments => _attachments.values;

  bool add(ChatMessage message) {
    final id = message.id;
    if (!ids.add(id)) return false;
    if (!message.outbound) _incoming.add(id);
    if (message.attachment case final attachment?) {
      _attachments[id] = attachment.id;
    }
    if (message.groupFile != null) _groupFiles.add(id);
    return true;
  }

  bool remove(String id) {
    if (!ids.remove(id)) return false;
    _incoming.remove(id);
    _attachments.remove(id);
    _groupFiles.remove(id);
    return true;
  }

  void clear() {
    ids.clear();
    _incoming.clear();
    _attachments.clear();
    _groupFiles.clear();
  }
}

/// Both a chat row and each tile in an album can be a drag endpoint.
/// A hit on a tile wins over its enclosing album.
class MessageRangeTarget extends MetaData {
  MessageRangeTarget({
    super.key,
    required int index,
    int length = 1,
    required super.child,
  }) : super(
         metaData: _Span(index, index + length - 1),
         behavior: HitTestBehavior.opaque,
       );
}

class _Span {
  const _Span(this.first, this.last);
  final int first;
  final int last;
}

/// Own the gesture above the lazy list, so scrolling the first pressed
/// message out of the cache does not end a drag. Indices run oldest first.
class ChatRangeSelection extends StatefulWidget {
  const ChatRangeSelection({
    super.key,
    required this.messages,
    required this.scroll,
    required this.selected,
    required this.onEdit,
    required this.child,
  });

  final List<ChatMessage> messages;
  final ScrollController scroll;
  final MessageSelection selected;
  final ValueChanged<VoidCallback> onEdit;
  final Widget child;

  @override
  State<ChatRangeSelection> createState() => _ChatRangeSelectionState();
}

class _ChatRangeSelectionState extends State<ChatRangeSelection>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  Duration _lastTick = Duration.zero;
  double _velocity = 0;
  Offset _pointer = Offset.zero;
  _Span? _anchor;
  bool _dragging = false;
  late _Span _current;
  late bool _add;
  // Only roll back IDs actually changed by this gesture on reversal.
  final _changed = <String>{};

  @override
  void didUpdateWidget(ChatRangeSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_anchor == null) return;
    // Incoming messages at the end are fine. Never extend a stale index
    // across a history replacement, reorder or an externally cleared selection.
    bool moved(int i) =>
        i >= widget.messages.length ||
        i >= oldWidget.messages.length ||
        oldWidget.messages[i].id != widget.messages[i].id;
    if (moved(_current.first) ||
        moved(_current.last) ||
        moved(_anchor!.first) ||
        (_add && widget.selected.ids.isEmpty)) {
      _stop();
    }
  }

  RenderBox get _box => context.findRenderObject()! as RenderBox;

  _Span? _hit(Offset local) {
    final box = _box;
    final result = BoxHitTestResult();
    box.hitTest(result, position: local);
    for (final hit in result.path) {
      final target = hit.target;
      if (target is RenderMetaData && target.metaData is _Span) {
        return target.metaData as _Span;
      }
    }
    return null;
  }

  void _start(LongPressStartDetails details) {
    final span = _hit(_box.globalToLocal(details.globalPosition));
    if (span == null) return;
    _anchor = _current = span;
    _add = false;
    for (var i = span.first; i <= span.last; i++) {
      if (!widget.selected.ids.contains(widget.messages[i].id)) _add = true;
    }
    widget.onEdit(() => _apply(span.first, span.last));
    HapticFeedback.selectionClick();
  }

  void _apply(int first, int last) {
    for (var i = first; i <= last; i++) {
      final id = widget.messages[i].id;
      if (_add
          ? widget.selected.add(widget.messages[i])
          : widget.selected.remove(id)) {
        _changed.add(id);
      }
    }
  }

  void _restore(int first, int last) {
    for (var i = first; i <= last; i++) {
      final id = widget.messages[i].id;
      if (!_changed.remove(id)) continue;
      if (_add) {
        widget.selected.remove(id);
      } else {
        widget.selected.add(widget.messages[i]);
      }
    }
  }

  void _extend() {
    final anchor = _anchor;
    if (anchor == null) return;
    final box = _box;
    final local = box.globalToLocal(_pointer);
    // Keep targeting rows when a finger moves into the app bar or composer.
    final position = Offset(
      local.dx.clamp(20.0, math.max(20.0, box.size.width - 20)),
      local.dy.clamp(1.0, math.max(1.0, box.size.height - 1)),
    );
    var span = _hit(position);
    if (span == null && widget.scroll.hasClients) {
      // The list ends with padding, and can begin with a date divider.
      // Moving into either gutter must still include the final message.
      final scroll = widget.scroll.position;
      if (local.dy <= 18 && scroll.pixels >= scroll.maxScrollExtent) {
        span = const _Span(0, 0);
      } else if (local.dy >= box.size.height - 18 &&
          scroll.pixels <= scroll.minScrollExtent) {
        final end = widget.messages.length - 1;
        span = _Span(end, end);
      }
    }
    if (span == null) return;
    final first = math.min(anchor.first, span.first);
    final last = math.max(anchor.last, span.last);
    if (first == _current.first && last == _current.last) return;
    widget.onEdit(() {
      _restore(_current.first, first - 1);
      _restore(last + 1, _current.last);
      _apply(first, _current.first - 1);
      _apply(_current.last + 1, last);
      _current = _Span(first, last);
    });
  }

  void _move(LongPressMoveUpdateDetails details) {
    if (_anchor == null ||
        (!_dragging && details.offsetFromOrigin.distance < 6)) {
      return;
    }
    _dragging = true;
    _pointer = details.globalPosition;
    _extend();
    final box = _box;
    final y = box.globalToLocal(_pointer).dy;
    final edge = math.min(60.0, box.size.height / 4);
    if (edge <= 0) return;
    // The list is reversed. Dragging toward its top reveals older messages.
    _velocity =
        560 *
        ((edge - y).clamp(0, edge) -
            (y - box.size.height + edge).clamp(0, edge)) /
        edge;
    if (_velocity == 0) {
      _ticker?.stop();
    } else if (_ticker?.isActive != true) {
      _lastTick = Duration.zero;
      (_ticker ??= createTicker(_tick)).start();
    }
  }

  void _tick(Duration elapsed) {
    if (!widget.scroll.hasClients || _anchor == null) {
      _stop();
      return;
    }
    final seconds = (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    if (seconds <= 0) return;
    _extend();
    final position = widget.scroll.position;
    final target = (position.pixels + _velocity * math.min(seconds, .05)).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (target == position.pixels) {
      _ticker?.stop();
    } else {
      widget.scroll.jumpTo(target);
    }
  }

  void _stop() {
    _ticker?.stop();
    _anchor = null;
    _dragging = false;
    _changed.clear();
  }

  @override
  void dispose() {
    _ticker?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    excludeFromSemantics: true,
    onLongPressStart: _start,
    onLongPressMoveUpdate: _move,
    onLongPressEnd: (_) => _stop(),
    onLongPressCancel: _stop,
    child: widget.child,
  );
}

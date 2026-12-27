import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_locales.dart';
import '../conest_theme.dart';

/// The desktop sidebar and contact picker use the same inset search field.
/// On a phone the chat search replaces the title directly in the app bar.
InputDecoration courierSearchDecoration(
  BuildContext context,
  ConestPalette palette, {
  required String hint,
  required VoidCallback? clear,
  bool inAppBar = false,
}) {
  final outline = OutlineInputBorder(
    borderRadius: BorderRadius.circular(20),
    borderSide: BorderSide.none,
  );
  return InputDecoration(
    hintText: hint,
    hintMaxLines: 1,
    hintStyle: TextStyle(color: palette.inkSoft, fontSize: inAppBar ? 17 : 14),
    filled: !inAppBar,
    fillColor: palette.panel2,
    prefixIcon: inAppBar
        ? null
        : Icon(Icons.search, color: palette.inkSoft, size: 19),
    prefixIconConstraints: const BoxConstraints(minWidth: 34),
    suffixIcon: clear == null
        ? null
        : IconButton(
            tooltip: l10nOf(context).uiClearSearch67300D,
            icon: const Icon(Icons.close, size: 20),
            onPressed: clear,
          ),
    suffixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
    isDense: true,
    contentPadding: EdgeInsetsDirectional.fromSTEB(0, 9, inAppBar ? 0 : 10, 9),
    border: outline,
    enabledBorder: outline,
    focusedBorder: inAppBar
        ? outline
        : outline.copyWith(borderSide: BorderSide(color: palette.primaryInk)),
  );
}

/// Handle folder cycling inside the wide chat shell, including before the
/// first click. Regular Tab and Shift+Tab keep their normal focus traversal.
class CourierFolderShortcuts extends StatelessWidget {
  const CourierFolderShortcuts({
    super.key,
    required this.onStep,
    required this.child,
  });

  final ValueChanged<int> onStep;
  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: true,
    skipTraversal: true,
    includeSemantics: false,
    onKeyEvent: (_, event) {
      final keys = HardwareKeyboard.instance;
      if (event.logicalKey != LogicalKeyboardKey.tab ||
          !keys.isControlPressed ||
          keys.isAltPressed ||
          keys.isMetaPressed) {
        return KeyEventResult.ignored;
      }
      if (event is KeyDownEvent) onStep(keys.isShiftPressed ? -1 : 1);
      return KeyEventResult.handled;
    },
    child: child,
  );
}

/// Wait for horizontal drag recognition so vertical scrolling, taps and
/// long-press actions still belong to the list. Only commit on release.
class CourierFolderSwipe extends StatefulWidget {
  const CourierFolderSwipe({
    super.key,
    required this.onStep,
    required this.owner,
    required this.allowDrag,
    required this.child,
  });

  final ValueChanged<int>? onStep;
  final Object owner;
  final bool allowDrag;
  final Widget child;

  @override
  State<CourierFolderSwipe> createState() => _CourierFolderSwipeState();
}

class _CourierFolderSwipeState extends State<CourierFolderSwipe> {
  Offset? _start;

  @override
  void didUpdateWidget(CourierFolderSwipe oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.owner != oldWidget.owner || widget.onStep == null) {
      _start = null;
    }
  }

  void _finish(DragEndDetails details) {
    final start = _start;
    _start = null;
    if (start == null) return;
    final velocity = details.primaryVelocity ?? 0;
    final fling = velocity.abs() >= 200;
    if (!widget.allowDrag) {
      // Preserve the velocity-only behavior on existing builds.
      if (fling) _step(velocity);
      return;
    }
    final delta = details.globalPosition - start;
    if (!fling && delta.dx.abs() < 88) return;
    if (delta.dx.abs() < 36 || delta.dx.abs() < delta.dy.abs()) return;
    // Reversing a drag just before release cancels the gesture.
    if (fling && velocity.sign != delta.dx.sign) return;
    _step(delta.dx);
  }

  void _step(double dx) {
    final forward =
        (dx < 0) == (Directionality.of(context) == TextDirection.ltr);
    widget.onStep?.call(forward ? 1 : -1);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onStep != null;
    // A cancelled pointer can still produce onEnd after the drag won.
    return Listener(
      onPointerCancel: (_) => _start = null,
      child: GestureDetector(
        onHorizontalDragDown: enabled
            ? (details) => _start = details.globalPosition
            : null,
        onHorizontalDragCancel: enabled ? () => _start = null : null,
        onHorizontalDragEnd: enabled ? _finish : null,
        child: widget.child,
      ),
    );
  }
}

/// A fixed-height desktop rail can reveal even an unbuilt folder in one
/// scroll, without moving keyboard focus away from the composer.
class CourierFolderRail extends StatefulWidget {
  const CourierFolderRail({
    super.key,
    required this.selectedIndex,
    required this.itemCount,
    required this.itemBuilder,
  });

  final int selectedIndex;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  static const itemExtent = 68.0;

  @override
  State<CourierFolderRail> createState() => _CourierFolderRailState();
}

class _CourierFolderRailState extends State<CourierFolderRail> {
  final _scroll = ScrollController(keepScrollOffset: false);

  @override
  void initState() {
    super.initState();
    if (widget.selectedIndex > 0) _reveal();
  }

  @override
  void didUpdateWidget(CourierFolderRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedIndex != widget.selectedIndex) _reveal();
  }

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || widget.selectedIndex < 0) return;
      final position = _scroll.position;
      const extent = CourierFolderRail.itemExtent;
      final start = widget.selectedIndex * extent;
      final end = start + extent;
      if (start < position.pixels) {
        _scroll.jumpTo(start);
      } else if (end > position.pixels + position.viewportDimension) {
        _scroll.jumpTo(end - position.viewportDimension);
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListView.builder(
    padding: EdgeInsets.zero,
    controller: _scroll,
    itemCount: widget.itemCount,
    itemExtent: CourierFolderRail.itemExtent,
    itemBuilder: (context, index) {
      final item = widget.itemBuilder(context, index);
      // The final control adds a folder and is never selectable.
      if (index == widget.itemCount - 1) return item;
      return Semantics(
        selected: widget.selectedIndex == index,
        button: true,
        child: item,
      );
    },
  );
}

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../conest_theme.dart';

/// Selectable text inside a chat bubble. Our own bubbles are filled with the
/// accent colour, which is also the selection colour, so the default
/// highlight is invisible on them: they get the bubble's text colour,
/// translucent, instead.
class BubbleSelectionArea extends StatelessWidget {
  const BubbleSelectionArea({
    super.key,
    required this.outbound,
    required this.palette,
    required this.child,
    this.enabled = true,
    this.onSelectedTap,
    this.onSelectionChanged,
    this.contextMenuBuilder,
  });

  final bool enabled;
  final VoidCallback? onSelectedTap;
  final bool outbound;
  final ConestPalette palette;
  final Widget child;
  final ValueChanged<SelectedContent?>? onSelectionChanged;
  final SelectableRegionContextMenuBuilder? contextMenuBuilder;

  /// The highlight on an own bubble.
  static Color outboundSelectionColor(ConestPalette palette) =>
      palette.outboundText.withValues(alpha: 0.28);

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return DefaultSelectionStyle.merge(
      selectionColor: outbound ? outboundSelectionColor(palette) : null,
      child: SelectionArea(
        onSelectionChanged: onSelectionChanged,
        contextMenuBuilder: contextMenuBuilder,
        // A second hold can select words. A tap still toggles this message
        // and must never open a link, start a transfer or vote in a poll.
        child: onSelectedTap == null
            ? child
            : GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onSelectedTap,
                child: AbsorbPointer(child: child),
              ),
      ),
    );
  }
}

/// The time stays outside SelectionArea so copying never includes a receipt.
/// Wrap handles the normal single line and all rich content. For a short
/// paragraph, reuse Flutter's actual glyph boxes to check the last line.
class BubbleWithReceipt extends Wrap {
  BubbleWithReceipt({
    super.key,
    required Widget content,
    required Widget receipt,
    required this.plainText,
  }) : super(
         alignment: WrapAlignment.end,
         crossAxisAlignment: WrapCrossAlignment.end,
         spacing: 9,
         runSpacing: 2,
         children: [content, receipt],
       );

  final bool plainText;

  @override
  RenderWrap createRenderObject(BuildContext context) => _ReceiptWrap()
    ..alignment = alignment
    ..crossAxisAlignment = crossAxisAlignment
    ..spacing = spacing
    ..runSpacing = runSpacing
    ..textDirection = Directionality.of(context)
    ..plainText = plainText;

  @override
  void updateRenderObject(BuildContext context, RenderWrap renderObject) {
    super.updateRenderObject(context, renderObject);
    (renderObject as _ReceiptWrap).plainText = plainText;
  }
}

class _ReceiptWrap extends RenderWrap {
  bool _plainText = false;

  set plainText(bool value) {
    if (_plainText == value) return;
    _plainText = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    super.performLayout();
    if (!_plainText || childCount != 2) return;
    final content = firstChild!;
    final receipt = lastChild!;
    final position = receipt.parentData! as WrapParentData;
    if (position.offset.dy < content.size.height ||
        receipt.size.width + spacing >= content.size.width ||
        receipt.size.height >= content.size.height) {
      return;
    }

    RenderParagraph? paragraph;
    var count = 0;
    void visit(RenderObject child) {
      if (count > 1) return;
      if (child is RenderParagraph) {
        count++;
        paragraph = child;
      } else {
        child.visitChildren(visit);
      }
    }

    visit(content);
    final text = paragraph;
    if (count != 1 || text == null) return;
    final target = Offset(
      position.offset.dx,
      content.size.height - receipt.size.height,
    );
    final exclusion = Rect.fromLTRB(
      target.dx - spacing,
      target.dy,
      target.dx + receipt.size.width + spacing,
      content.size.height,
    );
    final boxes = text.getBoxesForSelection(
      TextSelection(
        baseOffset: 0,
        extentOffset: text.text.toPlainText().length,
      ),
    );
    if (boxes.isEmpty) return;
    final origin = text.localToGlobal(Offset.zero, ancestor: this);
    for (final box in boxes) {
      if (box.toRect().shift(origin).overlaps(exclusion)) return;
    }
    position.offset = target;
    size = constraints.constrain(Size(size.width, content.size.height));
  }
}

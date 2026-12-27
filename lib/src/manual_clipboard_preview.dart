import 'package:flutter/widgets.dart';

import 'manual_clipboard_send.dart';

/// Mount after explicit paste. Remove when sending or dismissing the preview.
/// [targetChanges] must signal each account, login, device or key change,
/// including revocation. It never observes the system clipboard.
class ManualClipboardPreview extends StatefulWidget {
  const ManualClipboardPreview({
    super.key,
    required this.flow,
    required this.targetChanges,
  });

  final ManualClipboardSend flow;
  final Listenable targetChanges;

  @override
  State<ManualClipboardPreview> createState() => _ManualClipboardPreviewState();
}

class _ManualClipboardPreviewState extends State<ManualClipboardPreview> {
  @override
  void initState() {
    super.initState();
    widget.targetChanges.addListener(_invalidate);
  }

  void _invalidate() {
    // Cancel synchronously even if the original target returns before build.
    widget.flow.cancel();
    setState(() {});
  }

  @override
  void didUpdateWidget(ManualClipboardPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.targetChanges, widget.targetChanges)) {
      oldWidget.targetChanges.removeListener(_invalidate);
      oldWidget.flow.cancel();
      widget.targetChanges.addListener(_invalidate);
    } else if (!identical(oldWidget.flow, widget.flow)) {
      oldWidget.flow.cancel();
    }
  }

  @override
  void dispose() {
    widget.targetChanges.removeListener(_invalidate);
    widget.flow.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.flow.preview;
    return text == null ? const SizedBox.shrink() : Text(text);
  }
}

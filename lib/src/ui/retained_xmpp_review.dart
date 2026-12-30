import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../messenger_controller.dart';

class RetainedXmppCopyButton extends StatelessWidget {
  const RetainedXmppCopyButton({
    super.key,
    required this.controller,
    required this.attachmentId,
    required this.outbound,
  });

  final MessengerController controller;
  final String attachmentId;
  final bool outbound;

  Future<void> _review(BuildContext context) async {
    final review = controller.reviewXmppCopy(attachmentId);
    if (review == null) return;
    try {
      if (review.outbound != outbound) return;
      await showDialog<void>(
        context: context,
        builder: (_) => _ReviewDialog(controller, review),
      );
    } finally {
      review.cancel();
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = l10nOf(context);
    return TextButton.icon(
      onPressed: () => _review(context),
      icon: Icon(
        outbound ? Icons.cloud_upload_outlined : Icons.cloud_download_outlined,
      ),
      label: Text(outbound ? strings.xmppCopyUpload : strings.xmppCopyDownload),
    );
  }
}

class _ReviewDialog extends StatefulWidget {
  const _ReviewDialog(this.controller, this.review);
  final MessengerController controller;
  final RetainedXmppReview review;

  @override
  State<_ReviewDialog> createState() => _ReviewDialogState();
}

class _ReviewDialogState extends State<_ReviewDialog> {
  bool _busy = false;

  @override
  void dispose() {
    widget.review.cancel();
    super.dispose();
  }

  Future<void> _confirm() async {
    if (_busy || !widget.review.available) return;
    setState(() => _busy = true);
    final done = await widget.review.confirm();
    if (!mounted) return;
    if (done && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context);
      return;
    }
    setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final strings = l10nOf(context);
      final review = widget.review;
      final action = review.outbound
          ? strings.xmppCopyUpload
          : strings.xmppCopyDownload;
      return AlertDialog(
        scrollable: true,
        title: Text(action),
        content: _busy || review.available
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    review.fileName,
                    style: Theme.of(context).textTheme.titleSmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(review.account, textDirection: TextDirection.ltr),
                  Text(review.service, textDirection: TextDirection.ltr),
                  const SizedBox(height: 12),
                  Text(
                    review.outbound
                        ? strings.xmppCopyUploadInfo
                        : strings.xmppCopyDownloadInfo,
                  ),
                  if (_busy) ...[
                    const SizedBox(height: 12),
                    const LinearProgressIndicator(),
                  ],
                ],
              )
            : Text(strings.xmppCopyUnavailable),
        actions: [
          TextButton(
            onPressed: () {
              review.cancel();
              Navigator.pop(context);
            },
            child: Text(strings.actionCancel),
          ),
          FilledButton(
            onPressed: !_busy && review.available ? _confirm : null,
            child: Text(action),
          ),
        ],
      );
    },
  );
}

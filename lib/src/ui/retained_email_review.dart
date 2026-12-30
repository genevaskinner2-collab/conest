import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../app_locales.dart';
import '../messenger_controller.dart';

extension on RetainedEmailAction {
  String label(AppLocalizations strings) => switch (this) {
    RetainedEmailAction.request => strings.mailCopyRequest,
    RetainedEmailAction.send => strings.mailCopySend,
    RetainedEmailAction.download => strings.mailCopyDownload,
  };

  String details(AppLocalizations strings) => switch (this) {
    RetainedEmailAction.request => strings.mailCopyRequestInfo,
    RetainedEmailAction.send => strings.mailCopySendInfo,
    RetainedEmailAction.download => strings.mailCopyDownloadInfo,
  };

  IconData get icon => switch (this) {
    RetainedEmailAction.request => Icons.mail_outline,
    RetainedEmailAction.send => Icons.send_outlined,
    RetainedEmailAction.download => Icons.download_outlined,
  };
}

class RetainedEmailCopyButton extends StatelessWidget {
  const RetainedEmailCopyButton({
    super.key,
    required this.controller,
    required this.attachmentId,
    required this.action,
  });

  final MessengerController controller;
  final String attachmentId;
  final RetainedEmailAction action;

  Future<void> _review(BuildContext context) async {
    final review = controller.reviewEmailCopy(attachmentId);
    if (review == null) return;
    try {
      if (review.action != action) return;
      await showDialog<void>(
        context: context,
        builder: (_) => _ReviewDialog(controller, review),
      );
    } finally {
      review.cancel();
    }
  }

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: () => _review(context),
    icon: Icon(action.icon),
    label: Text(action.label(l10nOf(context))),
  );
}

class _ReviewDialog extends StatefulWidget {
  const _ReviewDialog(this.controller, this.review);
  final MessengerController controller;
  final RetainedEmailReview review;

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
      final action = review.action.label(strings);
      final sending = review.action == RetainedEmailAction.send;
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
                  const SizedBox(height: 8),
                  Text(
                    '${sending ? review.account : review.otherMailbox} → '
                    '${sending ? review.otherMailbox : review.account}',
                    textDirection: TextDirection.ltr,
                  ),
                  const SizedBox(height: 12),
                  Text(review.action.details(strings)),
                  if (_busy) ...[
                    const SizedBox(height: 12),
                    const LinearProgressIndicator(),
                  ],
                ],
              )
            : Text(strings.mailCopyUnavailable),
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

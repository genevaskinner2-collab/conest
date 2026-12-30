import 'dart:async';

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../messenger_controller.dart';

Future<void> showMatrixCopyReview(
  BuildContext context,
  MessengerController controller,
  String attachmentId,
) async {
  final review = controller.reviewMatrixCopy(attachmentId);
  if (review == null) return;
  try {
    await showDialog<void>(
      context: context,
      builder: (context) => _MatrixCopyDialog(review),
    );
  } finally {
    review.close();
  }
}

class _MatrixCopyDialog extends StatefulWidget {
  const _MatrixCopyDialog(this.review);

  final MatrixCopyReview review;

  @override
  State<_MatrixCopyDialog> createState() => _MatrixCopyDialogState();
}

class _MatrixCopyDialogState extends State<_MatrixCopyDialog> {
  final _choices = <MatrixCopyChoice>[];
  MatrixCopyChoice? _selected;
  bool _searching = true;
  bool _busy = false;
  bool _failed = false;
  late final StreamSubscription<MatrixCopyChoice> _files;

  @override
  void initState() {
    super.initState();
    _files = widget.review.choices().listen(
      (choice) {
        if (mounted) setState(() => _choices.add(choice));
      },
      onDone: () {
        if (mounted) setState(() => _searching = false);
      },
      onError: (Object _) {
        if (mounted) {
          setState(() {
            _searching = false;
            _failed = true;
          });
        }
      },
      cancelOnError: true,
    );
  }

  @override
  void dispose() {
    widget.review.close();
    unawaited(_files.cancel());
    super.dispose();
  }

  Future<void> _submit() async {
    final choice = _selected;
    if (_busy || choice == null || !choice.available) return;
    setState(() => _busy = true);
    final done = await widget.review.download(choice);
    if (!mounted) return;
    if (done && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _selected = null;
      _busy = false;
      _failed = !done;
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.review.controller,
      widget.review.client,
    ]),
    builder: (context, _) {
      final strings = l10nOf(context);
      final active = widget.review.current;
      final rows = active && !_busy
          ? _choices.where((row) => row.available).toList(growable: false)
          : const <MatrixCopyChoice>[];
      return AlertDialog(
        title: Text(strings.matrixCopyAction),
        contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
        content: SizedBox(
          width: 420,
          height: 340,
          child: !active
              ? Text(strings.matrixCopyUnavailable)
              : ListView(
                  children: [
                    Text(
                      widget.review.attachmentName,
                      style: Theme.of(context).textTheme.titleSmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      widget.review.account,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 8),
                    Text(strings.matrixCopyInfo),
                    const SizedBox(height: 12),
                    if (_busy || _searching) const LinearProgressIndicator(),
                    if (!_busy && _failed)
                      Text(
                        strings.matrixCopyUnavailable,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      )
                    else if (!_busy && !_searching && rows.isEmpty)
                      Text(strings.matrixCopyEmpty),
                    for (final choice in rows)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        onTap: () => setState(() {
                          _selected = choice;
                          _failed = false;
                        }),
                        selected: _selected == choice,
                        leading: Icon(
                          _selected == choice
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked,
                        ),
                        title: Text(
                          choice.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          choice.room,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              widget.review.close();
              Navigator.pop(context);
            },
            child: Text(strings.actionCancel),
          ),
          FilledButton(
            onPressed: _busy || _selected?.available != true ? null : _submit,
            child: Text(strings.matrixCopyConfirm),
          ),
        ],
      );
    },
  );
}

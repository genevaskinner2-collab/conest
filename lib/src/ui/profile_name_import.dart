import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// One reviewed change. Create a fresh instance for every revision, even
/// when signing back in as the same user. Labels come from the trusted UI.
final class ProfileNamePreview {
  ProfileNamePreview({
    required this.sourceLabel,
    required this.targetLabel,
    required this.currentName,
    required this.proposedName,
  });

  final String sourceLabel;
  final String targetLabel;
  final String currentName;
  final String proposedName;
}

/// Whether the source is a distinct, bounded single-line display name.
bool canImportProfileName(String proposed, String current) {
  if (proposed.length > 128) return false;
  final name = proposed.trim();
  // UTF-8 replaces unpaired surrogates, changing the approved name.
  if (name.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff)) {
    return false;
  }
  final controls = RegExp(r'[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]');
  return name.isNotEmpty && name != current.trim() && !controls.hasMatch(name);
}

/// Clear or replace [preview] synchronously on cancellation, provider
/// revocation, local account switch or local name change. Keep it alive
/// until this returns. Bind [updateDisplayName] to the issuing controller.
///
/// A stale dialog never switches to a new proposal. Only the displayed,
/// trimmed name is passed to the existing writer, never a bio or avatar.
Future<bool> confirmProfileNameImport(
  BuildContext context, {
  required ValueListenable<ProfileNamePreview?> preview,
  required String title,
  required String applyLabel,
  required Future<void> Function(String) updateDisplayName,
}) async {
  final original = preview.value;
  if (original == null ||
      !canImportProfileName(original.proposedName, original.currentName)) {
    return false;
  }
  final name = original.proposedName.trim();

  // A generic route result (including true) is not explicit approval.
  // Only this dialog's Apply action holds the per-preview token.
  final approval = Object();
  var submitting = false;
  void finish(BuildContext dialog, [Object? result]) {
    if (!submitting &&
        dialog.mounted &&
        ModalRoute.of(dialog)?.isCurrent == true) {
      submitting = true;
      Navigator.pop(dialog, result);
    }
  }

  final accepted = await showDialog<Object>(
    context: context,
    builder: (dialog) => ValueListenableBuilder<ProfileNamePreview?>(
      valueListenable: preview,
      builder: (context, current, _) {
        final valid = identical(current, original);
        return AlertDialog(
          scrollable: true,
          title: Text(title),
          content: valid
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(original.targetLabel),
                    Text(original.currentName),
                    const Divider(),
                    Text(original.sourceLabel),
                    Text(name),
                  ],
                )
              : null,
          actions: [
            TextButton(
              onPressed: () => finish(dialog),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            if (valid)
              FilledButton(
                onPressed: () => finish(dialog, approval),
                child: Text(applyLabel),
              ),
          ],
        );
      },
    ),
  );
  if (!identical(accepted, approval) ||
      !context.mounted ||
      !identical(preview.value, original)) {
    return false;
  }
  await updateDisplayName(name);
  return true;
}

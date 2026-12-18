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
  if (original == null || original.proposedName.length > 128) return false;
  final name = original.proposedName.trim();
  final controls = RegExp(r'[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]');
  if (name.isEmpty ||
      name == original.currentName.trim() ||
      controls.hasMatch(name)) {
    return false;
  }

  final accepted = await showDialog<bool>(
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
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            if (valid)
              FilledButton(
                onPressed: () {
                  if (ModalRoute.of(dialog)?.isCurrent == true) {
                    Navigator.pop(dialog, true);
                  }
                },
                child: Text(applyLabel),
              ),
          ],
        );
      },
    ),
  );
  if (accepted != true ||
      !context.mounted ||
      !identical(preview.value, original)) {
    return false;
  }
  await updateDisplayName(name);
  return true;
}

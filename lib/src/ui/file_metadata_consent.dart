import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../file_metadata_consent.dart';

Future<bool> showFileMetadataConsent(
  BuildContext context,
  String fileName, {
  bool partial = false,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (_) =>
          FileMetadataConsentDialog(fileName: fileName, partial: partial),
    ) ??
    false;

/// A client with a revocable account can own its route, so the file name
/// disappears with the account even if the user has not answered yet.
class FileMetadataConsentDialog extends StatelessWidget {
  const FileMetadataConsentDialog({
    super.key,
    required this.fileName,
    required this.partial,
  });

  final String fileName;
  final bool partial;

  @override
  Widget build(BuildContext context) {
    final labels = l10nOf(context);
    return AlertDialog(
      title: Text(labels.uiSendWithItsDetailsF287FB),
      content: Text(fileMetadataConsentText(fileName, partial: partial)),
      scrollable: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(labels.actionCancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(labels.uiSendAnyway911263),
        ),
      ],
    );
  }
}

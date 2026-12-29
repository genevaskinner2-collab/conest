import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../storage.dart';
import 'route_visibility.dart';

/// Export is independent of device linking. The owner key retires the
/// confirmation and picker completion when the panel changes profiles.
class SavedRecoveryReceiptButton extends StatefulWidget {
  const SavedRecoveryReceiptButton({super.key, required this.prepare});

  final Future<SavedRecoveryExport> Function() prepare;

  @override
  State<SavedRecoveryReceiptButton> createState() =>
      _SavedRecoveryReceiptButtonState();
}

class _SavedRecoveryReceiptButtonState
    extends State<SavedRecoveryReceiptButton> {
  bool _busy = false;

  bool get _visible => mounted && allContainingRoutesCurrent(context);
  bool get _active =>
      _visible &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  Future<void> _export() async {
    if (_busy || !_active) return;
    final prepare = widget.prepare;
    final text = l10nOf(context);
    setState(() => _busy = true);
    SavedRecoveryExport? receipt;
    String? notice;
    try {
      final consent = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(text.savedRecoveryExport),
          content: SingleChildScrollView(
            child: Text(text.savedRecoveryExportHelp),
          ),
          actions: [
            TextButton(
              key: const ValueKey('saved-recovery-cancel'),
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(text.actionCancel),
            ),
            FilledButton(
              key: const ValueKey('saved-recovery-confirm'),
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(text.savedRecoveryExport),
            ),
          ],
        ),
      );
      if (consent != true || !_active) return;
      receipt = await prepare();
      if (!_active) return;
      if (!receipt.current) throw SavedRecoveryRequired();
      // On Android the system creates a new document and FilePicker writes
      // its bytes. Desktop pickers choose only a path, so reserve it below.
      final mobile = Platform.isAndroid || Platform.isIOS;
      final time = DateTime.now().toUtc().millisecondsSinceEpoch;
      final path = await FilePicker.saveFile(
        dialogTitle: text.savedRecoveryExport,
        fileName: 'conest-saved-$time.conest-recovery',
        bytes: mobile ? receipt.bytes : null,
      );
      if (path == null || !_visible) return;
      if (path.isEmpty) throw SavedRecoveryRequired();
      if (!mobile) await receipt.saveNew(File(path));
      notice = receipt.current
          ? text.savedRecoverySaved
          : text.savedRecoveryExportChanged;
    } catch (_) {
      // Picker errors can include the destination or provider URI.
      notice = receipt?.current == false
          ? text.savedRecoveryExportChanged
          : text.savedRecoveryExportFailed;
    } finally {
      if (mounted) setState(() => _busy = false);
      if (mounted && notice != null && _visible) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(notice)));
      }
    }
  }

  @override
  Widget build(BuildContext context) => TextButton.icon(
    key: const ValueKey('saved-recovery-export'),
    icon: const Icon(Icons.save_alt_outlined),
    label: Text(l10nOf(context).savedRecoveryExport),
    onPressed: _busy ? null : _export,
  );
}

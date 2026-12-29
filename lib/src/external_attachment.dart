import 'dart:io';

import 'package:path/path.dart' as p;

import 'file_metadata_consent.dart';

/// Both filename and metadata settings come from the current Conest profile.
/// Keep a temporary cleaned file alive until the provider finishes reading.
final class ExternalAttachmentPolicy {
  const ExternalAttachmentPolicy({required this.clean, required this.rename});

  final Future<String?> Function(
    String path,
    String fileName, {
    bool acceptPartial,
  })
  clean;
  final String Function(String name) rename;

  Future<void> send({
    required String path,
    required String name,
    required bool Function() current,
    required Future<bool> Function(bool partial) confirm,
    required Future<void> Function(String source, String outgoingName) upload,
  }) async {
    if (!current()) return;
    String? cleaned;
    try {
      cleaned = await clean(path, name);
    } on FileMetadataException catch (error) {
      if (!current() || !await confirm(error.partial) || !current()) return;
      if (error.partial) {
        cleaned = await clean(path, name, acceptPartial: true);
        // Consent for a partial copy never authorizes the complete original.
        if (cleaned == null) throw StateError('Cleaned file unavailable.');
      }
    }
    if (cleaned != null && p.equals(p.absolute(cleaned), p.absolute(path))) {
      throw StateError('Expected a separate file.');
    }
    try {
      if (!current()) return;
      await upload(cleaned ?? path, rename(name));
    } finally {
      if (cleaned != null) {
        try {
          await File(cleaned).delete();
        } on FileSystemException {
          // Spool cleanup may already have reclaimed it. Do not retry a send.
        }
      }
    }
  }
}

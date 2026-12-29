/// Shared by direct, group and scheduled file consent.
String fileMetadataConsentText(String fileName, {bool partial = false}) =>
    partial
    ? 'Some details may remain in $fileName. Send it anyway?'
    : 'The location, camera, author and date details of $fileName '
          'could not be removed. Send it with them?';

/// Metadata removal failed for a file the user asked to send without it.
/// Sending the file with remaining details needs their consent.
class FileMetadataException implements Exception {
  const FileMetadataException(this.fileName, {this.partial = false});

  final String fileName;
  final bool partial;

  @override
  String toString() => fileMetadataConsentText(fileName, partial: partial);
}

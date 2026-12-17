import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// One bounded object, not a whole file. The signed transfer or group event
/// must authenticate every field before the scheduler may use this offer.
final class ProviderDescriptor {
  ProviderDescriptor({
    required this.providerId,
    required this.transferId,
    required this.objectId,
    required this.recipientId,
    required this.length,
    required this.digest,
    required this.expiresAtMs,
    this.groupId,
    this.membershipId,
  }) {
    if ((groupId == null) != (membershipId == null) ||
        length < 1 ||
        length > maxBytes ||
        expiresAtMs <= 0 ||
        expiresAtMs > 9007199254740991 ||
        digest.length != 64 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      throw const FormatException('Invalid provider descriptor');
    }
    for (final id in [
      providerId,
      transferId,
      objectId,
      recipientId,
      ?groupId,
      ?membershipId,
    ]) {
      if (id.isEmpty ||
          id.length > 128 ||
          !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
        throw const FormatException('Invalid provider identifier');
      }
    }
  }

  static const maxBytes = 4 * 1024 * 1024;
  final String providerId;
  final String transferId;
  final String objectId;
  final String recipientId;
  final int length;
  final String digest;
  final int expiresAtMs;
  final String? groupId;
  final String? membershipId;

  /// Local restart key only. A matching hash is never authorization.
  late final String binding = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            providerId,
            transferId,
            objectId,
            recipientId,
            length,
            digest,
            expiresAtMs,
            groupId,
            membershipId,
          ]),
        ),
      )
      .toString();
}

abstract interface class FileProvider {
  String get id;
  bool get retainsContent;

  /// Bound reads at [descriptor.length] and stop work on [cancelled].
  Future<Uint8List> fetch(
    ProviderDescriptor descriptor,
    Future<void> cancelled,
  );
}

/// Supplied by the authenticated transfer owner. Consult live local policy,
/// not claims from the remote provider or a persisted session.
abstract interface class ProviderAccess {
  String get recipientId;
  bool authenticates(ProviderDescriptor descriptor);
  bool isMember(String groupId, String membershipId, String recipientId);
  bool allowsRetention(ProviderDescriptor descriptor);
}

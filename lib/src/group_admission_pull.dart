part of 'models.dart';

/// Recovery information for an interrupted group invitation. This records
/// the original public identity bindings and proof identifiers. The owner's
/// transport identity is part of the membership pin. Current contacts supply
/// routing, and signed history still decides membership.
abstract final class GroupPullDescriptor {
  static const limit = 8;
  static const _required = {
    'group',
    'proof',
    'issuer',
    'issuerAccount',
    'issuerKey',
    'recipient',
    'recipientAccount',
    'recipientKey',
    'owner',
    'ownerAccount',
    'ownerKey',
    'ownerSigning',
  };
  static const _optional = {
    'root',
    'issuerSigning',
    'pairing',
    'recipientSigning',
    'recipientAccountKey',
    'ownerIroh',
  };
  static final _id = RegExp(r'^[0-9a-f]{64}$');

  static Map<String, dynamic>? read(Object? input) {
    if (input is! Map<String, dynamic> ||
        input.length > _required.length + _optional.length + 3 ||
        input['v'] is! int ||
        input['v'] != 1) {
      return null;
    }
    final at = input['at'];
    final version = input['version'];
    if (at is! int ||
        at <= 0 ||
        at > 8640000000000000000 ||
        version is! int ||
        version < 1 ||
        version > 0xffffffff) {
      return null;
    }
    final row = <String, dynamic>{'v': 1, 'at': at, 'version': version};
    bool take(String key) {
      final value = input[key];
      if (value is! String ||
          value.isEmpty ||
          value.length > (key == 'group' ? 128 : 512) ||
          ((key == 'proof' || key == 'root' || key == 'ownerIroh') &&
              !_id.hasMatch(value))) {
        return false;
      }
      row[key] = value;
      return true;
    }

    for (final key in _required) {
      if (!take(key)) return null;
    }
    for (final key in _optional) {
      if (input.containsKey(key) && !take(key)) return null;
    }
    if (input.length != row.length ||
        row['issuer'] == row['recipient'] ||
        row['owner'] == row['recipient']) {
      return null;
    }
    if (row['issuer'] == row['owner'] &&
        (row['issuerAccount'] != row['ownerAccount'] ||
            row['issuerKey'] != row['ownerKey'] ||
            row['issuerSigning'] != row['ownerSigning'])) {
      return null;
    }
    return Map.unmodifiable(row);
  }

  /// Reject duplicates for a group instead of choosing one conflicting
  /// issuer or proof. Copy all accepted scalars out of mutable decoded maps.
  static List<Map<String, dynamic>> decode(Object? raw) {
    if (raw is! List || raw.isEmpty || raw.length > limit) return const [];
    final seen = <String>{};
    final accepted = <String, Map<String, dynamic>>{};
    for (final item in raw) {
      final row = read(item);
      if (row == null) continue;
      final id = row['group'] as String;
      if (seen.add(id)) {
        accepted[id] = row;
      } else {
        accepted.remove(id);
      }
    }
    return List.unmodifiable(accepted.values);
  }
}

import 'dart:convert';
import 'dart:typed_data';

/// The service-to-service wire header remains one version byte followed by
/// the 56-character v3 host and ".onion". The size limit includes both.
abstract final class TorFrame {
  static const maxBytes = 1 << 20;
  static const _maxEncoded = (maxBytes + 2) ~/ 3 * 4;
  static const _version = 1;
  static const _hostBytes = 62;
  static const _header = _hostBytes + 1;
  static final _host = RegExp(r'^[a-z2-7]{56}\.onion$');

  static bool validHost(String value) =>
      value.length == _hostBytes && _host.hasMatch(value);

  static Uint8List pack(String sender, Uint8List frame) {
    if (!validHost(sender) || frame.length > maxBytes - _header) {
      throw ArgumentError('Invalid Tor frame.');
    }
    // Keep a single private snapshot even for a view into a larger envelope.
    final size = _header + frame.length;
    return Uint8List(size)
      ..[0] = _version
      ..setRange(1, _header, sender.codeUnits)
      ..setRange(_header, size, frame);
  }

  /// Older libraries and channel adapters use base64 event payloads.
  static Uint8List? decode(String encoded) {
    if (encoded.isEmpty || encoded.length > _maxEncoded) return null;
    try {
      final bytes = base64Decode(encoded);
      return bytes.isNotEmpty && bytes.length <= maxBytes ? bytes : null;
    } on FormatException {
      return null;
    }
  }

  static (String, Uint8List)? unpack(Object? data) {
    final bytes = switch (data) {
      Uint8List typed => typed,
      String text => decode(text),
      _ => null,
    };
    if (bytes == null ||
        bytes.length <= _header ||
        bytes.length > maxBytes ||
        bytes.first != _version) {
      return null;
    }
    final sender = String.fromCharCodes(bytes, 1, _header);
    if (!validHost(sender)) return null;
    return (sender, Uint8List.sublistView(bytes, _header));
  }
}

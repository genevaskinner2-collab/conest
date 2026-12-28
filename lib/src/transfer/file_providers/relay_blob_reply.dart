import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

/// Responses are observations about exactly the requested object(s). They
/// cannot introduce another deletion target, resume offset or download size.
abstract final class RelayBlobReply {
  static const partBytes = 192 * 1024;

  static Uint8List part(
    Map<String, dynamic> body, {
    required int size,
    required int offset,
  }) {
    final expected = min(partBytes, size - offset);
    final data = body['data'];
    // Deployed relays use read_exact for every range, including the last
    // short part, and echo the object's total size and requested offset.
    if (offset < 0 ||
        expected <= 0 ||
        body['size'] is! int ||
        body['size'] != size ||
        body['offset'] is! int ||
        body['offset'] != offset ||
        data is! String ||
        data.length > ((expected + 2) ~/ 3) * 4) {
      throw StateError('The relay returned an invalid blob range.');
    }
    final bytes = base64Decode(data);
    if (bytes.length != expected) {
      throw StateError('The relay returned an incomplete blob range.');
    }
    return bytes;
  }

  /// Legacy relays omit "busy". Ignore malformed or overlong lists and
  /// intersect each valid reply with the exact request, including retries.
  static Set<String> matching(Object? reply, List<String> requested) {
    if (reply is! List || reply.length > 64 || requested.length > 64) {
      return <String>{};
    }
    final found = <String>{
      for (final hash in reply)
        if (hash is String && hash.length == 64) hash,
    };
    return {
      for (final hash in requested)
        if (found.contains(hash)) hash,
    };
  }
}

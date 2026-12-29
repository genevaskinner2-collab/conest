import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

typedef _Native =
    Int32 Function(Pointer<Uint8>, UintPtr, Pointer<Uint8>, UintPtr);
typedef _Plan = int Function(Pointer<Uint8>, int, Pointer<Uint8>, int);

abstract interface class MatrixAccountApi {
  MatrixAccountPolicy? get accountPolicy;
}

/// Always resolve policy and SDK commands from the same binary. A mixed
/// installation can still operate the main Matrix account.
final class MatrixAccountPolicy {
  MatrixAccountPolicy._(this._plan);
  final _Plan _plan;

  static MatrixAccountPolicy? load(DynamicLibrary library) {
    const name = 'conest_matrix_accounts_v1';
    if (!library.providesSymbol(name)) return null;
    return MatrixAccountPolicy._(library.lookupFunction<_Native, _Plan>(name));
  }

  /// Public binding metadata only. Never pass a grant to the planner.
  static Map<String, Object?> _binding(Map<String, dynamic> session) => {
    for (final field in const [
      'userId',
      'deviceId',
      'store',
      'homeserver',
      'oauthClientId',
    ])
      if (session[field] is String) field: session[field],
  };

  List<int?> plan({
    required List<Map<String, dynamic>> saved,
    required Map<String, dynamic>? primary,
    required String edit,
    String? expected,
    Map<String, dynamic>? next,
  }) {
    final bytes = utf8.encode(
      jsonEncode({
        'edit': edit,
        if (primary != null) 'primary': _binding(primary),
        'saved': [for (final session in saved) _binding(session)],
        'expected': ?expected,
        if (next != null) 'next': _binding(next),
      }),
    );
    if (bytes.length > 128 * 1024) throw const FormatException();
    return using((arena) {
      final input = arena<Uint8>(bytes.length);
      input.asTypedList(bytes.length).setAll(0, bytes);
      final output = arena<Uint8>(1024);
      final size = _plan(input, bytes.length, output, 1024);
      if (size <= 0 || size > 1024) throw const FormatException();
      return (jsonDecode(utf8.decode(output.asTypedList(size))) as List)
          .cast<int?>();
    });
  }
}

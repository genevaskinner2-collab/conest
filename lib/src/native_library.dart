import 'dart:io';

/// Locations to try for `conest_native`, honouring CONEST_NATIVE_LIBRARY.
Iterable<String> conestNativeLibraryCandidates() sync* {
  final override = Platform.environment['CONEST_NATIVE_LIBRARY'];
  if (override != null && override.trim().isNotEmpty) yield override.trim();
  final name = Platform.isWindows
      ? 'conest_native.dll'
      : Platform.isMacOS
      ? 'libconest_native.dylib'
      : 'libconest_native.so';
  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    final directory = File(Platform.resolvedExecutable).parent.path;
    yield '$directory${Platform.pathSeparator}$name';
    yield '$directory${Platform.pathSeparator}lib${Platform.pathSeparator}$name';
  }
  yield name;
}

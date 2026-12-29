import 'dart:ffi';

import '../native_library.dart';

/// Use the same binary for every Conest policy in this isolate, including
/// partial upgrades. A missing symbol keeps the corresponding legacy path.
final DynamicLibrary? telegramNativeLibrary = _load();

DynamicLibrary? _load() {
  for (final path in conestNativeLibraryCandidates()) {
    try {
      return DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
  }
  return null;
}

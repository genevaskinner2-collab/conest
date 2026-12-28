// Opt-in host-only test with two disposable peers on a private interface.
// Example from a shell with a temporary volume large enough for three copies
// and 10% free space. Omit CONEST_LAN_MATRIX_SIZES for the full matrix.
//
// CONEST_RUN_LAN_SIZE_MATRIX=1 CONEST_LAN_MATRIX_ROOT=/tmp \
// CONEST_LAN_MATRIX_SIZES=1,30,100,1024,2048,4GB,4096 \
// flutter test --no-pub -r expanded test/messenger_controller_test.dart \
//   --plain-name 'certification matrix transfers'
//
// LAN_MATRIX timings are cumulative from sendAttachmentSource through
// staging, verified receiver delivery and sender completion. Fixture creation
// and the independent byte comparison are timed separately.

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conest/src/storage_capacity.dart';
import 'package:flutter/foundation.dart' show listEquals;

const _mib = 1024 * 1024;

// Keep previous certification sizes available. A bare integer always means
// MiB. The two 4 GB cases exercise a partial block and the 32-bit boundary.
const _matrixSizes = <String, int>{
  '1': _mib,
  '5': 5 * _mib,
  '15': 15 * _mib,
  '30': 30 * _mib,
  '100': 100 * _mib,
  '125': 125 * _mib,
  '1000': 1000 * _mib,
  '1024': 1024 * _mib,
  '2000': 2000 * _mib,
  '2048': 2048 * _mib,
  '4GB': 4000000000,
  '4096': 4096 * _mib,
};

List<int> lanMatrixSizes(String? selection) {
  if (selection == null) return _matrixSizes.values.toList();
  final sizes = <int>{};
  for (final item in selection.split(',')) {
    final bytes = _matrixSizes[item.trim()];
    if (bytes == null || !sizes.add(bytes)) {
      throw FormatException(
        'Invalid or duplicate LAN size "$item". Choose from '
        '${_matrixSizes.keys.join(', ')} (MiB unless labeled GB).',
      );
    }
  }
  return sizes.toList();
}

// flutter_tester has no disk_space_2 plugin. Query the actual fixture volume
// instead of using the normal controller tests' simulated disk capacity.
Future<StorageCapacity> lanMatrixCapacity(String path) async {
  final measurement = Platform.isWindows
      ? await Process.run(
          'powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'$d=[IO.DriveInfo]::new([IO.Path]::GetPathRoot($env:CONEST_VOLUME_PATH)); '
                r'Write-Output "$($d.TotalSize) $($d.AvailableFreeSpace)"',
          ],
          environment: {'CONEST_VOLUME_PATH': path},
        )
      : await Process.run('df', ['-Pk', path], environment: {'LC_ALL': 'C'});
  if (measurement.exitCode != 0) {
    throw StateError('Could not measure LAN fixture volume capacity.');
  }
  final output = measurement.stdout.toString().trim();
  final match = Platform.isWindows
      ? RegExp(r'^(\d+) (\d+)$').firstMatch(output)
      : RegExp(r'\s(\d+)\s+\d+\s+(\d+)\s+\d+%').firstMatch(output);
  if (match == null) throw StateError('Unrecognized capacity measurement.');
  final unit = Platform.isWindows ? 1 : 1024;
  return StorageCapacity(
    totalBytes: int.parse(match[1]!) * unit,
    freeBytes: int.parse(match[2]!) * unit,
  );
}

void checkLanMatrixSpace(StorageCapacity capacity, int bytes) {
  // Source + immutable spool + receiver, with room for metadata and the
  // same 10% reserve that applies during an ordinary attachment transfer.
  final budget = bytes * 3 + 16 * _mib;
  if (!capacity.canAllocate(budget)) {
    throw StateError(
      'Need $budget bytes plus 10% reserve, ${capacity.freeBytes} free. '
      'Choose a larger CONEST_LAN_MATRIX_ROOT or smaller CONEST_LAN_MATRIX_SIZES.',
    );
  }
}

/// Generate one repeatable, high-entropy MiB. Stamp each block with its exact
/// 64-bit offset so a repeated, missing or reordered block cannot pass.
Uint8List _pattern() {
  final random = Random(1977);
  final data = Uint8List(_mib);
  for (var i = 0; i < data.length; i++) {
    data[i] = random.nextInt(256);
  }
  return data;
}

Future<void> writeLanMatrixFixture(File file, int bytes) async {
  final block = _pattern();
  final stamp = ByteData.sublistView(block);
  final target = await file.open(mode: FileMode.writeOnly);
  try {
    for (var offset = 0; offset < bytes; offset += _mib) {
      stamp.setUint64(0, offset);
      await target.writeFrom(block, 0, min(bytes - offset, _mib));
    }
  } finally {
    await target.close();
  }
}

/// Independently compare every received byte with the generated pattern.
/// This is outside the timing window and needs two MiB at any file size.
Future<void> verifyLanMatrixFixture(File file, int bytes) async {
  final expected = _pattern();
  final stamp = ByteData.sublistView(expected);
  final actual = Uint8List(_mib);
  final expectedWords = Uint64List.sublistView(expected);
  final actualWords = Uint64List.sublistView(actual);
  final received = await file.open();
  try {
    if (await received.length() != bytes) {
      throw StateError('Incorrect LAN fixture length (expected $bytes).');
    }
    for (var offset = 0; offset < bytes; offset += _mib) {
      stamp.setUint64(0, offset);
      final count = min(bytes - offset, _mib);
      var read = 0;
      while (read < count) {
        final n = await received.readInto(actual, read, count);
        if (n == 0) throw StateError('Unexpected EOF at ${offset + read}.');
        read += n;
      }
      // Compare all bytes, eight at once. The last read can end mid-word.
      final words = count ~/ 8;
      if (count == _mib) {
        if (!listEquals(expectedWords, actualWords)) {
          throw StateError('LAN fixture mismatch in block at byte $offset.');
        }
      } else {
        for (var i = 0; i < words; i++) {
          if (expectedWords[i] != actualWords[i]) {
            throw StateError('LAN fixture mismatch at word ${offset + i * 8}.');
          }
        }
        for (var i = words * 8; i < count; i++) {
          if (expected[i] != actual[i]) {
            throw StateError('LAN fixture mismatch at byte ${offset + i}.');
          }
        }
      }
    }
  } finally {
    await received.close();
  }
}

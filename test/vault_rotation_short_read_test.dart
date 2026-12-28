import 'dart:io';
import 'dart:typed_data';

import 'package:conest/src/storage.dart';
import 'package:flutter_test/flutter_test.dart';

class _Primary extends Fake implements File {
  _Primary(this.handle);

  final _Handle handle;
  int opens = 0;

  @override
  String get path => 'vault';

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    expect(mode, FileMode.read);
    expect(++opens, 1, reason: 'A new handle could refer to a replacement.');
    return handle;
  }
}

class _Handle extends Fake implements RandomAccessFile {
  _Handle(this.steps, {this.finalLength = 8});

  final List<Object> steps;
  final int finalLength;
  final windows = <(int, int)>[];
  final fills = <List<int>>[];
  Uint8List? first;
  int cursor = 0;
  int lengthChecks = 0;
  int closes = 0;

  int _read(int start, int end) {
    expect(start, cursor);
    windows.add((start, end));
    if (steps.isEmpty) fail('Unexpected read after EOF or failure');
    final step = steps.removeAt(0);
    if (step is FileSystemException) throw step;
    final n = step as int;
    expect(n, inInclusiveRange(0, end - start));
    cursor += n;
    return n;
  }

  @override
  Future<Uint8List> read(int count) async {
    final n = _read(0, count);
    return first = Uint8List.fromList(List.generate(n, (i) => i + 10));
  }

  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    fills.add(buffer);
    final n = _read(start, end ?? buffer.length);
    for (var i = start; i < start + n; i++) {
      buffer[i] = i + 10;
    }
    return n;
  }

  @override
  Future<int> length() async {
    lengthChecks++;
    return finalLength;
  }

  @override
  Future<void> close() async {
    closes++;
  }
}

void main() {
  Future<Uint8List> read(_Handle handle) =>
      VaultStore.readRotationBytes(_Primary(handle), 8);

  test('vault rotation retains the original full-read buffer', () async {
    final handle = _Handle([8]);
    final result = await read(handle);
    expect(result, same(handle.first));
    expect(handle.fills, isEmpty);
    expect(handle.windows, [(0, 8)]);
    expect(handle.lengthChecks, 1);
    expect(handle.closes, 1);
  });

  test('vault rotation fills short reads on the original handle', () async {
    final handle = _Handle([2, 1, 3, 2]);
    final result = await read(handle);
    expect(result, [10, 11, 12, 13, 14, 15, 16, 17]);
    expect(handle.windows, [(0, 8), (2, 8), (3, 8), (6, 8)]);
    expect(handle.fills, everyElement(same(result)));
    expect(handle.lengthChecks, 1);
    expect(handle.closes, 1);
  });

  test('vault rotation stops immediately on EOF without progress', () async {
    for (final steps in [
      [0],
      [3, 2, 0],
    ]) {
      final handle = _Handle(steps);
      await expectLater(read(handle), throwsA(isA<FileSystemException>()));
      expect(handle.steps, isEmpty);
      expect(handle.closes, 1);
    }
  });

  test(
    'vault rotation propagates an interrupted read and retries cleanly',
    () async {
      const interrupted = FileSystemException('Interrupted', 'vault');
      final handle = _Handle([2, 3, interrupted]);
      await expectLater(read(handle), throwsA(same(interrupted)));
      expect(handle.windows, [(0, 8), (2, 8), (5, 8)]);
      expect(handle.closes, 1);
      final retry = _Handle([5, 3]);
      expect(await read(retry), [10, 11, 12, 13, 14, 15, 16, 17]);
      expect(retry.closes, 1);
    },
  );

  test('vault rotation rejects a primary that grew or shrank', () async {
    for (final length in [7, 9]) {
      for (final steps in [
        [8],
        [2, 6],
      ]) {
        final handle = _Handle(steps, finalLength: length);
        await expectLater(read(handle), throwsA(isA<FileSystemException>()));
        expect(handle.cursor, 8);
        expect(handle.lengthChecks, 1);
        expect(handle.closes, 1);
      }
    }
  });

  test('vault rotation rejects an out-of-budget size before opening', () async {
    const mib = 1 << 20;
    final limit = VaultStore.buffersBackup(2 * mib) ? 2 * mib : mib;
    final file = _Primary(_Handle([]));
    for (final size in [-1, limit + 1]) {
      await expectLater(
        VaultStore.readRotationBytes(file, size),
        throwsRangeError,
      );
    }
    expect(file.opens, 0);
  });
}

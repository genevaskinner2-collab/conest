import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:conest/src/debug_lab_payload.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('uses the exact requested size and clears the generated copy', () async {
    const size = 1024 * 1024 + 17;
    final path = await DebugLabPayload.stage(
      size,
      (source) => source.read((file) async {
        expect(await file.length(), size);
        return file;
      }),
      random: Random(0),
    );
    expect(await path.parent.exists(), isFalse);
  });

  test('a failed cancellation also retires its source', () async {
    late File path;
    await expectLater(
      DebugLabPayload.stage<void>(
        512,
        (source) => source.read<void>((file) async {
          path = file;
          expect(await file.length(), 512);
          throw StateError('cancel failed');
        }),
      ),
      throwsStateError,
    );
    expect(await path.parent.exists(), isFalse);
  });

  test('a send outliving its timed step keeps only its own source', () async {
    final finish = Completer<void>();
    late Future<int> pending;
    late File path;
    final source = await DebugLabPayload.stage(64, (source) async {
      pending = source.read((file) async {
        path = file;
        await finish.future;
        return file.length();
      });
      return source;
    }, random: Random(1));
    expect(await path.exists(), isTrue);
    await expectLater(source.read((file) => file.length()), throwsStateError);
    finish.complete();
    expect(await pending, 64);
    expect(await path.parent.exists(), isFalse);
  });
}

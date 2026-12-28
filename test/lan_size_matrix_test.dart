import 'dart:io';

import 'package:conest/src/storage_capacity.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/lan_size_matrix.dart';

void main() {
  test('LAN matrix distinguishes decimal 4 GB and binary 4 GiB', () {
    const expected = [
      1048576,
      31457280,
      104857600,
      1073741824,
      2147483648,
      4000000000,
      4294967296,
    ];
    expect(lanMatrixSizes('1, 30,100,1024,2048,4GB,4096'), expected);
    expect(lanMatrixSizes(null), containsAllInOrder(expected));
    for (final invalid in ['', '1,', '1,1', '1,invalid', '4097', '0', '-1']) {
      expect(() => lanMatrixSizes(invalid), throwsFormatException);
    }
  });

  test('LAN matrix checks free space before creating large files', () {
    const gib = 1 << 30;
    const good = StorageCapacity(freeBytes: 14 * gib, totalBytes: 16 * gib);
    const low = StorageCapacity(freeBytes: 13 * gib, totalBytes: 16 * gib);
    checkLanMatrixSpace(good, 4 * gib);
    expect(() => checkLanMatrixSpace(low, 4 * gib), throwsStateError);
  });

  test(
    'LAN matrix checks repeated blocks, short tails and truncation',
    () async {
      const bytes = 1024 * 1024 + 17;
      final root = await Directory.systemTemp.createTemp('lan-fixture-test-');
      addTearDown(() => root.delete(recursive: true));
      final file = File.fromUri(root.uri.resolve('fixture.bin'));
      await writeLanMatrixFixture(file, bytes);
      await verifyLanMatrixFixture(file, bytes);
      final content = await file.readAsBytes();
      content.last ^= 1;
      await file.writeAsBytes(content);
      await expectLater(verifyLanMatrixFixture(file, bytes), throwsStateError);
      content.last ^= 1;
      content.setRange(bytes - 17, bytes, content, 0);
      await file.writeAsBytes(content);
      await expectLater(verifyLanMatrixFixture(file, bytes), throwsStateError);
      await file.writeAsBytes(content.sublist(1));
      await expectLater(verifyLanMatrixFixture(file, bytes), throwsStateError);
    },
  );
}

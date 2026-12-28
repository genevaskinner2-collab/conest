import 'dart:io';
import 'package:conest/src/transfer/cache_inventory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('inventory bounds are checked before opening any file', () async {
    final expected = Platform.environment['CONEST_CACHE_INVENTORY_NATIVE'];
    if (expected != null) expect(CacheInventory.isNative, expected == '1');
    expect(await CacheInventory.check('', const []), isEmpty);
    expect(
      () => CacheInventory.check('', List.filled(513, ('a' * 64, 1))),
      throwsRangeError,
    );
  });

  test(
    'native cache matches actual lengths for each reference',
    () async {
      final root = await Directory.systemTemp.createTemp('inventory-');
      addTearDown(() => root.delete(recursive: true));
      final key = 'b' * 64;
      final name = p.join(root.path, key);
      final actual = await File(name).writeAsBytes([1, 2, 3]);
      await Directory(p.join(root.path, 'c' * 64)).create();
      if (!Platform.isWindows) {
        await Link(p.join(root.path, 'd' * 64)).create(name);
      }
      final refs = [
        (key, 3),
        (key, 4),
        ('a' * 64, 0),
        ('c' * 64, 0),
        ('d' * 64, 3),
        ('../$key', 3),
        ('../${'e' * 61}', 3),
        ('\u0162' * 64, 3),
        (key, -1),
      ];
      expect(await CacheInventory.check(root.path, refs), [
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
      ]);
      await actual.writeAsBytes([1, 2]);
      expect(
        await CacheInventory.check(root.path, List.filled(512, (key, 3))),
        everyElement(0),
      );
      await actual.delete();
      expect(await CacheInventory.check(root.path, [(key, 3)]), [0]);
    },
    skip: CacheInventory.isNative ? false : 'Native cache adapter absent',
  );
}

import 'package:conest/src/storage_capacity.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryProbe {
  final samples = <String, CapacitySample>{};
  final reads = <String>[];

  Future<CapacitySample?> call(String path) async {
    reads.add(path);
    if (!samples.containsKey(path)) throw StateError('Unexpected path');
    return samples[path];
  }
}

void main() {
  test('the selected path determines capacity and preserves reserve', () async {
    final memory = _MemoryProbe();
    memory.samples['a'] = (freeMiB: 2.0, totalMiB: 10.0);
    memory.samples['b'] = (freeMiB: 0.0, totalMiB: 10.0);
    const mib = 1024 * 1024;
    final a = (await readStorageCapacity('a', memory.call))!;
    expect(a.freeBytes, 2 * mib);
    expect(a.totalBytes, 10 * mib);
    expect(a.canAllocate(mib), isTrue);
    expect(a.canAllocate(mib + 1), isFalse);
    final b = (await readStorageCapacity('b', memory.call))!;
    expect(b.canAllocate(1, reserveFraction: 0), isFalse);
    expect(memory.reads, ['a', 'b']);
  });

  test('fractional bytes round down and later reads see changes', () async {
    final memory = _MemoryProbe();
    memory.samples['a'] = (freeMiB: 1.9 / 1048576, totalMiB: 1.0);
    expect((await readStorageCapacity('a', memory.call))!.freeBytes, 1);
    memory.samples['a'] = (freeMiB: 0.0, totalMiB: 1.0);
    expect((await readStorageCapacity('a', memory.call))!.freeBytes, 0);
  });

  test('missing or unavailable measurements stay unknown', () async {
    expect(await readStorageCapacity('a', (_) async => null), isNull);
    expect(
      await readStorageCapacity('a', (_) async => throw Exception()),
      isNull,
    );
  });

  test('invalid readings cannot authorize allocations', () async {
    final memory = _MemoryProbe();
    for (final n in [-1.0, double.nan, double.infinity]) {
      memory.samples['a'] = (freeMiB: n, totalMiB: 1.0);
      expect(await readStorageCapacity('a', memory.call), isNull);
      memory.samples['a'] = (freeMiB: 0.0, totalMiB: n);
      expect(await readStorageCapacity('a', memory.call), isNull);
    }
    memory.samples['a'] = (freeMiB: 0.0, totalMiB: 0.0);
    expect(await readStorageCapacity('a', memory.call), isNull);
  });

  test('free space cannot exceed the measured volume', () async {
    final memory = _MemoryProbe();
    memory.samples['a'] = (freeMiB: 2.0, totalMiB: 1.0);
    expect(await readStorageCapacity('a', memory.call), isNull);
    memory.samples['a'] = (freeMiB: 1.0, totalMiB: 1.0);
    final full = await readStorageCapacity('a', memory.call);
    expect(full!.canAllocate(1048576, reserveFraction: 0), isTrue);
    expect(memory.reads, ['a', 'a']);
  });

  test('a positive total below one byte stays unknown', () async {
    final memory = _MemoryProbe();
    memory.samples['a'] = (freeMiB: 0.0, totalMiB: 0.5 / 1048576);
    expect(await readStorageCapacity('a', memory.call), isNull);
    expect(memory.reads, ['a']);
  });

  if (kIsWeb) {
    test('browser default never probes a native path', () async {
      final StorageCapacityProvider provider = defaultStorageCapacityProvider;
      expect(await provider('unavailable'), isNull);
    });
  }
}

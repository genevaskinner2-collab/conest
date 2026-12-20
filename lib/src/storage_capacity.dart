import 'storage_capacity_stub.dart'
    if (dart.library.io) 'storage_capacity_io.dart'
    as platform;

class StorageCapacity {
  const StorageCapacity({required this.freeBytes, required this.totalBytes});

  final int freeBytes;
  final int totalBytes;

  bool canAllocate(int bytes, {double reserveFraction = 0.10}) {
    if (bytes < 0 || freeBytes < bytes || totalBytes <= 0) return false;
    final reserve = (totalBytes * reserveFraction).ceil();
    return freeBytes - bytes >= reserve;
  }
}

typedef StorageCapacityProvider =
    Future<StorageCapacity?> Function(String path);

/// A missing measurement is unknown capacity, never an unlimited quota.
typedef CapacitySample = ({double freeMiB, double totalMiB});
typedef CapacityProbe = Future<CapacitySample?> Function(String path);

Future<StorageCapacity?> defaultStorageCapacityProvider(String path) =>
    readStorageCapacity(path, platform.probeCapacity);

/// Native and in-memory probes use the same units and rounding rules.
Future<StorageCapacity?> readStorageCapacity(
  String path,
  CapacityProbe probe,
) async {
  try {
    const bytesPerMiB = 1024 * 1024;
    final sample = await probe(path);
    if (sample == null ||
        !sample.freeMiB.isFinite ||
        !sample.totalMiB.isFinite ||
        sample.freeMiB < 0 ||
        sample.freeMiB > sample.totalMiB ||
        sample.totalMiB < 1 / bytesPerMiB) {
      return null;
    }
    return StorageCapacity(
      freeBytes: (sample.freeMiB * bytesPerMiB).floor(),
      totalBytes: (sample.totalMiB * bytesPerMiB).floor(),
    );
  } catch (_) {
    return null;
  }
}

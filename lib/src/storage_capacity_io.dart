import 'package:disk_space_2/disk_space_2.dart';

Future<({double freeMiB, double totalMiB})?> probeCapacity(String path) async {
  final free = await DiskSpace.getFreeDiskSpaceForPath(path);
  if (free == null) return null;
  final total = await DiskSpace.getTotalDiskSpace;
  if (total == null) return null;
  return (freeMiB: free, totalMiB: total);
}

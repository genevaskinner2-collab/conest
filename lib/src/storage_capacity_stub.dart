/// No native disk paths are available on this platform.
Future<({double freeMiB, double totalMiB})?> probeCapacity(String path) async =>
    null;

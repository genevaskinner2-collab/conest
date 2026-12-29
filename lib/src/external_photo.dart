/// Limits for private previews in external clients. The decoder verifies
/// actual dimensions even when the server omitted or misstated them.
abstract final class ExternalPhoto {
  static const bytes = 20 * 1024 * 1024;
  static const _edge = 16384;
  static const _pixels = 40000000;

  static bool dimensions(int width, int height) =>
      width > 0 &&
      width <= _edge &&
      height > 0 &&
      height <= _edge &&
      width * height <= _pixels;
}

import 'dart:ffi';
import 'native_library.dart' show conestNativeLibraryCandidates;

typedef _AttachedNative = Int32 Function(Uint8, Int64);
typedef _Attached = int Function(int, int);
typedef _RequestNative = Int32 Function(Uint8, Int64, Int64, Uint32);
typedef _Request = int Function(int, int, int, int);
typedef _Calls = ({_Attached attached, _Request request});
final _calls = _load();
bool get nativePreviewAvailable => _calls != null;

_Calls? _load() {
  const attached = 'conest_conversation_attachment_preview_v1';
  const request = 'conest_conversation_preview_request_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    if (!library.providesSymbol(attached) || !library.providesSymbol(request)) {
      return null;
    }
    final calls = (
      attached: library.lookupFunction<_AttachedNative, _Attached>(
        attached,
        isLeaf: true,
      ),
      request: library.lookupFunction<_RequestNative, _Request>(
        request,
        isLeaf: true,
      ),
    );
    if (calls.attached(31, 20000) != 2 ||
        calls.attached(23, 1) != 0 ||
        calls.attached(51, 16385) != 1 ||
        calls.attached(51, -2) != -1 ||
        calls.request(15, 100, 100, 500) != 1 ||
        calls.request(5, 0, 3600000000, 0) != 3 ||
        calls.request(9, 0, 0, 200) != 2 ||
        calls.request(1, 0, 0, 200) != 0) {
      throw StateError('Conversation preview ABI mismatch.');
    }
    return calls;
  }
  return null;
}

enum AttachedPreview { omit, text, thumbnail }

AttachedPreview attachedPreview({
  required bool current,
  required bool enabled,
  required bool sending,
  required bool attach,
  required bool link,
  required bool same,
  required int? imageBytes,
}) {
  final native = _calls;
  if (native != null) {
    final flags =
        (current ? 1 : 0) |
        (enabled ? 2 : 0) |
        (sending ? 4 : 0) |
        (attach ? 8 : 0) |
        (link ? 16 : 0) |
        (same ? 32 : 0);
    return AttachedPreview.values[native.attached(flags, imageBytes ?? -1)];
  }
  if (!current || !enabled || !link || !(sending ? attach : same)) {
    return AttachedPreview.omit;
  }
  return imageBytes != null && (sending || imageBytes <= 16 * 1024)
      ? AttachedPreview.thumbnail
      : AttachedPreview.text;
}

enum PreviewRequest { skip, cached, join, start }

PreviewRequest previewRequest({
  required bool active,
  required int? age,
  required int? failedAge,
  required bool loading,
  required int outstanding,
}) {
  final native = _calls;
  if (native != null) {
    final flags =
        (active ? 1 : 0) |
        (age != null ? 2 : 0) |
        (failedAge != null ? 4 : 0) |
        (loading ? 8 : 0);
    return PreviewRequest.values[native.request(
      flags,
      age ?? 0,
      failedAge ?? 0,
      outstanding,
    )];
  }
  if (!active) return PreviewRequest.skip;
  if (age != null && age <= 7 * Duration.microsecondsPerDay) {
    return PreviewRequest.cached;
  }
  if (failedAge != null &&
      failedAge >= 0 &&
      failedAge < Duration.microsecondsPerHour) {
    return PreviewRequest.skip;
  }
  if (loading) return PreviewRequest.join;
  return outstanding >= 200 ? PreviewRequest.skip : PreviewRequest.start;
}

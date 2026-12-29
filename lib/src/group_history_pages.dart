/// Page requests are local to the visible conversation and its journal.
/// A newly imported earlier event makes even an exhausted cursor obsolete.
final class GroupHistoryPages {
  Object? _scope;
  GroupPageRequest? _latest;
  String? _cursor;
  bool _exhausted = false;
  bool _loading = false;

  bool get loading => _loading;
  bool get exhausted => _exhausted;

  void bind(Object scope) {
    if (scope == _scope) return;
    _scope = scope;
    _latest = null;
    _cursor = null;
    _loading = false;
    _exhausted = false;
  }

  GroupPageRequest? start(Object scope) {
    bind(scope);
    if (_loading || _exhausted) return null;
    _loading = true;
    return _latest = GroupPageRequest._(_cursor);
  }

  bool current(GroupPageRequest request, Object scope) =>
      identical(_latest, request) && scope == _scope;

  bool finish(
    GroupPageRequest request,
    Object scope, {
    required String? next,
    bool failed = false,
  }) {
    if (!identical(_latest, request) || !_loading) return false;
    bind(scope);
    if (_latest == null) return false;
    _loading = false;
    if (!failed) {
      _cursor = next;
      _exhausted = next == null;
    }
    return true;
  }
}

final class GroupPageRequest {
  const GroupPageRequest._(this.before);
  final String? before;
}

/// In the reversed group list increasing pixels moves a row down the screen.
/// Do not chase an old anchor if the reader scrolled while a page was loading.
double? groupHistoryAnchor({
  required double startPixels,
  required double pixels,
  required double top,
  required double previousTop,
  required double min,
  required double max,
}) {
  if ((pixels - startPixels).abs() >= 0.5) return null;
  final delta = top - previousTop;
  if (!delta.isFinite || delta.abs() < 0.5) return null;
  final target = (pixels - delta).clamp(min, max).toDouble();
  return (target - pixels).abs() < 0.5 ? null : target;
}

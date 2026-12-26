/// Lives only on an idle history debounce started by a newly displayed
/// direct text. A second text can leave the pull available for a file
/// notice instead of spending it in the middle of the burst.
final class GroupHistoryTextBurst {
  GroupHistoryTextBurst(this._firstId, this._start);

  final String _firstId;
  final DateTime _start;
  bool _extended = false;
  bool _ordinary = false;

  static const debounce = Duration(seconds: 1);

  /// Returns a replacement delay, or null to leave the timer alone.
  /// A non-text cause owns the original deadline, even when it joins late.
  Duration? join(DateTime now, String? textId) {
    if (_ordinary || textId == _firstId) return null;
    final elapsed = now.difference(_start);
    if (textId == null) {
      _ordinary = true;
      if (!_extended) return null;
      return elapsed.isNegative || elapsed >= debounce
          ? Duration.zero
          : debounce - elapsed;
    }
    if (_extended || elapsed.isNegative || elapsed >= debounce) return null;
    _extended = true;
    // At most three seconds from the first text, even under sustained load.
    return const Duration(seconds: 2);
  }
}

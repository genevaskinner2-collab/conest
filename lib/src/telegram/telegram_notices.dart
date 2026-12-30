import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_native.dart';

typedef _Native =
    Int32 Function(Pointer<Int64>, Size, Uint8, Int64, Int64, Size, Size);
typedef _Observe = int Function(Pointer<Int64>, int, int, int, int, int, int);
typedef TelegramNoticeDecision = ({bool retire, int? index});

/// Numeric replay and withdrawal state for one TDLib login. OS alert tokens
/// and message bodies never enter this buffer. A retired login cannot
/// transfer its high-water marks to another session.
final class TelegramNotices implements Finalizable {
  static const capacity = 256;
  static const _words = 6 * capacity;
  static const _input = 4 * capacity;
  static const _maxId = (1 << 53) - 1;
  static const _maxNumber = 0x7fffffff;
  static final _native = _load();
  static bool get native => _native != null;

  static _Observe? _load() {
    const symbol = 'conest_telegram_notices_v1';
    final library = telegramNativeLibrary;
    if (library == null || !library.providesSymbol(symbol)) return null;
    return library.lookupFunction<_Native, _Observe>(symbol, isLeaf: true);
  }

  static final _free = NativeFinalizer(calloc.nativeFree);
  late final Pointer<Int64> _state = _allocate();
  Pointer<Int64> _allocate() {
    final state = calloc<Int64>(_words);
    _free.attach(
      this,
      state.cast<Void>(),
      externalSize: _words * sizeOf<Int64>(),
    );
    return state;
  }

  // Legacy-only collections, never allocated alongside a native index.
  late final _seen = <int, int>{};
  late final _withdrawn = <(int, int)>{};

  TelegramNoticeDecision observe(
    int group,
    int prior,
    Iterable<int> added,
    Iterable<int> removed,
  ) {
    if (added is List<int> &&
        removed is List<int> &&
        added.length <= capacity &&
        removed.length <= capacity) {
      return _observe(group, prior, added, removed);
    }

    // TDLib can combine many removals and additions. Apply every removal
    // before considering additions, using the same fixed native buffer.
    final removals = <int>[];
    var retire = false;
    for (final id in removed) {
      removals.add(id);
      if (removals.length == capacity) {
        retire |= _observe(group, prior, const [], removals).retire;
        removals.clear();
      }
    }

    final additions = <int>[];
    var offset = 0;
    int? offer;
    var selected = 0;
    void consume() {
      final result = _observe(group, prior, additions, removals);
      retire |= result.retire;
      final at = result.index;
      if (at != null) {
        offer = offset + at;
        selected = additions[at];
      }
      offset += additions.length;
      additions.clear();
      removals.clear();
    }

    for (final id in added) {
      // The next chunk can supersede an earlier candidate, or contain
      // a duplicate of its highest ID. A duplicate cannot select either.
      if (offer != null && id >= selected && id <= _maxNumber) offer = null;
      additions.add(id);
      if (additions.length == capacity) consume();
    }
    if (additions.isNotEmpty || removals.isNotEmpty) consume();
    return (retire: retire, index: offer);
  }

  TelegramNoticeDecision _observe(
    int group,
    int prior,
    List<int> added,
    List<int> removed,
  ) {
    const none = (retire: false, index: null);
    if (added.length > capacity || removed.length > capacity) return none;
    final observe = _native;
    if (observe != null) {
      final state = _state;
      var slot = _input;
      for (final id in added) {
        state[slot++] = id;
      }
      for (final id in removed) {
        state[slot++] = id;
      }
      final result = observe(
        state,
        _words,
        0,
        group,
        prior,
        added.length,
        removed.length,
      );
      if (result < 0) return none;
      final index = (result & 0xffff) - 1;
      return (
        retire: result & 0x10000 != 0,
        index: index >= 0 && index < added.length ? index : null,
      );
    }
    if (group <= 0 || group > _maxNumber) return none;
    final floor = _seen[group] ?? 0;
    var high = floor;
    var retire = false;
    for (final id in removed) {
      if (id <= 0 || id > _maxNumber) continue;
      if (id == prior) retire = true;
      if (id > high) high = id;
    }
    int? offer;
    for (var i = 0; i < added.length; i++) {
      final id = added[i];
      if (id <= 0 || id > _maxNumber) continue;
      if (id > high) {
        high = id;
        offer = i;
      } else if (id == high) {
        offer = null;
      }
    }
    if (high > floor) {
      _seen.remove(group);
      _seen[group] = high;
      if (_seen.length > capacity) _seen.remove(_seen.keys.first);
    }
    return (retire: retire, index: offer);
  }

  bool allowed(int chat, int message) {
    final observe = _native;
    if (observe != null) {
      return observe(_state, _words, 2, chat, message, 0, 0) == 1;
    }
    return chat != 0 &&
        chat >= -_maxId &&
        chat <= _maxId &&
        message > 0 &&
        message <= _maxId &&
        !_withdrawn.contains((chat, message));
  }

  void withdraw(int chat, int message) {
    final observe = _native;
    if (observe != null) {
      observe(_state, _words, 1, chat, message, 0, 0);
    } else if (allowed(chat, message)) {
      _withdrawn.add((chat, message));
      if (_withdrawn.length > capacity) _withdrawn.remove(_withdrawn.first);
    }
  }
}

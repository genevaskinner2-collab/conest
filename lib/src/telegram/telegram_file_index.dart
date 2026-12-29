import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'telegram_models.dart';
import 'telegram_native.dart';

typedef _New = Pointer<Void> Function();
typedef _Free = Void Function(Pointer<Void>);
typedef _Replace =
    Uint8 Function(
      Pointer<Void>,
      Int64,
      Uint8,
      Int64,
      Int64,
      Pointer<Int64>,
      Size,
    );
typedef _Lookup =
    Int32 Function(Pointer<Void>, Int64, Uint8, Pointer<Int64>, Size);

final class _Bindings {
  _Bindings(DynamicLibrary library)
    : create = library.lookupFunction<_New, _New>(_newSymbol),
      free = library.lookupFunction<_Free, void Function(Pointer<Void>)>(
        _freeSymbol,
      ),
      finalizer = NativeFinalizer(
        library.lookup<NativeFunction<_Free>>(_freeSymbol),
      ),
      replace = library
          .lookupFunction<
            _Replace,
            int Function(Pointer<Void>, int, int, int, int, Pointer<Int64>, int)
          >(_replaceSymbol),
      lookup = library
          .lookupFunction<
            _Lookup,
            int Function(Pointer<Void>, int, int, Pointer<Int64>, int)
          >(_lookupSymbol);

  static const _newSymbol = 'conest_telegram_files_new_v1';
  static const _freeSymbol = 'conest_telegram_files_free_v1';
  static const _replaceSymbol = 'conest_telegram_files_replace_v1';
  static const _lookupSymbol = 'conest_telegram_files_lookup_v1';

  static _Bindings? load() {
    final library = telegramNativeLibrary;
    if (library == null ||
        !const [
          _newSymbol,
          _freeSymbol,
          _replaceSymbol,
          _lookupSymbol,
        ].every(library.providesSymbol)) {
      return null;
    }
    return _Bindings(library);
  }

  final _New create;
  final void Function(Pointer<Void>) free;
  final NativeFinalizer finalizer;
  final int Function(Pointer<Void>, int, int, int, int, Pointer<Int64>, int)
  replace;
  final int Function(Pointer<Void>, int, int, Pointer<Int64>, int) lookup;
}

/// Optional numeric hints for one TDLib login. Any failed write discards
/// the entire projection until reset. Legacy clients keep the full scan.
final class TelegramFileIndex implements Finalizable {
  static final _bindings = _Bindings.load();
  static bool get native => _bindings != null;
  static const _capacity = maxTelegramChats + 8;
  Pointer<Void> _handle = nullptr;
  bool _invalid = false;

  bool get allocated => _handle != nullptr;

  bool _ensure(_Bindings bindings) {
    if (_invalid) return false;
    if (allocated) return true;
    final handle = bindings.create();
    if (handle == nullptr) {
      _invalid = true;
      return false;
    }
    _handle = handle;
    bindings.finalizer.attach(this, handle, detach: this);
    return true;
  }

  void change(int chat, int? before, int? after) {
    final bindings = _bindings;
    if (bindings == null || before == after || !_ensure(bindings)) return;
    final mode = (before != null ? 1 : 0) | (after != null ? 2 : 0);
    if (bindings.replace(
          _handle,
          chat,
          mode,
          before ?? 0,
          after ?? 0,
          nullptr,
          0,
        ) !=
        1) {
      _invalidate();
    }
  }

  void replace(int chat, List<TgMessage> rows) {
    final bindings = _bindings;
    if (bindings == null || _invalid) return;
    if (rows.length > maxTelegramMessagesPerChat) {
      _invalidate();
      return;
    }
    final ids = [for (final row in rows) ?row.content.file?.id];
    if (ids.isEmpty && !allocated || !_ensure(bindings)) return;
    final ok = using((arena) {
      final data = ids.isEmpty
          ? nullptr.cast<Int64>()
          : arena<Int64>(ids.length);
      if (ids.isNotEmpty) data.asTypedList(ids.length).setAll(0, ids);
      return bindings.replace(_handle, chat, 0, 0, 0, data, ids.length);
    });
    if (ok != 1) _invalidate();
  }

  /// null requires a complete fallback scan. An empty list proves no loaded
  /// row matches. Passing null for the ID returns all file-bearing windows.
  List<int>? lookup(int? id) {
    final bindings = _bindings;
    if (bindings == null || _invalid) return null;
    if (!allocated) return const [];
    return using((arena) {
      final out = arena<Int64>(_capacity);
      final count = bindings.lookup(
        _handle,
        id ?? 0,
        id == null ? 1 : 0,
        out,
        _capacity,
      );
      if (count < 0 || count > _capacity) {
        _invalidate();
        return null;
      }
      if (count == 0) return const <int>[];
      return List<int>.generate(count, (i) => out[i], growable: false);
    });
  }

  void _invalidate() {
    clear();
    _invalid = true;
  }

  void clear() {
    _invalid = false;
    if (!allocated) return;
    final bindings = _bindings!;
    bindings.finalizer.detach(this);
    final old = _handle;
    _handle = nullptr;
    bindings.free(old);
  }
}

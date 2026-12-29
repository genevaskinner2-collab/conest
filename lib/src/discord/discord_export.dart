import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import '../native_library.dart';
import 'discord_account.dart';
import 'discord_directory.dart';

enum DiscordExportError { account, large, format, unavailable }

final class DiscordExportRow {
  DiscordExportRow._(Map row)
    : id = row['id'] as String,
      text = row['text'] as String,
      attached = row['attached'] == true,
      truncated = row['truncated'] == true,
      sent = DateTime.fromMillisecondsSinceEpoch(
        row['created'] as int,
        isUtc: true,
      );

  final String id;
  final String text;
  final bool attached;
  final bool truncated;
  final DateTime sent;
}

/// One explicit folder selection, only in memory while this login is open.
final class DiscordExport {
  DiscordExport(this._account, this._owner, String folder)
    : _folder = folder,
      _directory = _account.directory;

  final DiscordAccount _account;
  final Object _owner;
  final DiscordDirectory? _directory;
  String? _folder;
  bool _busy = false;
  List<DiscordExportRow> _rows = const [];
  DiscordExportRow? _channel;
  String? _before;

  bool get current =>
      _folder != null &&
      _directory != null &&
      identical(_account.incarnation, _owner) &&
      identical(_directory, _account.directory) &&
      _account.canConnect();

  List<DiscordExportRow> get rows => current ? _rows : const [];
  DiscordExportRow? get channel => current ? _channel : null;
  String? get next => current ? _before : null;

  void close() {
    _folder = null;
    _rows = const [];
    _channel = null;
    _before = null;
  }

  Future<void> read({
    DiscordExportRow? channel,
    String query = '',
    String? before,
  }) async {
    if (!current ||
        _busy ||
        channel != null &&
            !identical(channel, _channel) &&
            (_channel != null || !_rows.contains(channel)) ||
        !DiscordDirectory.features.localExport) {
      throw DiscordExportError.unavailable;
    }
    _busy = true;
    _rows = const [];
    _channel = channel;
    _before = null;
    try {
      final result = await _page(_entryPoint, {
        'folder': _folder,
        'expected': _directory!.userId,
        'channel': channel?.id,
        'before': before,
        'query': query,
      });
      if (!current) throw DiscordExportError.unavailable;
      if (result['error'] case final String key) {
        throw DiscordExportError.values.byName(key);
      }
      final values = result['rows'];
      if (result['owner'] != _directory.userId ||
          result['channel'] != channel?.id ||
          values is! List ||
          values.length > 32 ||
          result['more'] is! bool) {
        throw DiscordExportError.format;
      }
      _rows = List.unmodifiable(values.cast<Map>().map(DiscordExportRow._));
      if (result['more'] == true) _before = _rows.last.id;
    } on DiscordExportError {
      rethrow;
    } catch (_) {
      throw DiscordExportError.unavailable;
    } finally {
      _busy = false;
    }
  }
}

typedef _Native =
    Int32 Function(Pointer<Uint8>, UintPtr, Pointer<Uint8>, UintPtr);
typedef _Invoke = int Function(Pointer<Uint8>, int, Pointer<Uint8>, int);

final _entryPoint = _load();
int _load() {
  const name = 'conest_discord_export_v1';
  for (final path in conestNativeLibraryCandidates()) {
    final DynamicLibrary library;
    try {
      library = DynamicLibrary.open(path);
    } on ArgumentError {
      continue;
    }
    return library.providesSymbol(name)
        ? library.lookup<NativeFunction<_Native>>(name).address
        : 0;
  }
  return 0;
}

Future<Map<String, dynamic>> _page(int address, Map<String, Object?> request) =>
    Isolate.run(() {
      if (address == 0) throw DiscordExportError.unavailable;
      final invoke = Pointer<NativeFunction<_Native>>.fromAddress(
        address,
      ).asFunction<_Invoke>();
      final bytes = utf8.encode(jsonEncode(request));
      const size = 256 * 1024;
      return using((arena) {
        final source = arena<Uint8>(bytes.length);
        final output = arena<Uint8>(size);
        source.asTypedList(bytes.length).setAll(0, bytes);
        final length = invoke(source, bytes.length, output, size);
        if (length <= 0 || length > size) throw DiscordExportError.format;
        final data = output.asTypedList(length);
        try {
          return jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
        } finally {
          data.fillRange(0, length, 0);
        }
      });
    }, debugName: 'Conest Discord export');

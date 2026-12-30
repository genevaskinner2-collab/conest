part of 'discord_oauth.dart';

typedef _Open = Pointer<Void> Function();
typedef _Close = Void Function(Pointer<Void>);
typedef _Call =
    Int32 Function(
      Pointer<Void>,
      Pointer<Uint8>,
      UintPtr,
      Pointer<Uint8>,
      UintPtr,
    );
typedef _Invoke =
    int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Uint8>, int);

const _callName = 'conest_discord_http_call_v1';
const _outputLimit = 1024 * 1024 + 1024;

/// The owner opens a ticket with no network activity and can cancel a
/// request immediately, including while its worker isolate is starting.
final class _DiscordHttp implements Finalizable {
  _DiscordHttp._(this._bindings, this._handle) {
    _bindings.finalizer.attach(this, _handle, detach: this);
  }

  static final _available = _HttpBindings.load();

  factory _DiscordHttp() {
    final bindings = _available;
    if (bindings == null) throw DiscordSignInError.unavailable;
    final handle = bindings.open();
    if (handle == nullptr) throw DiscordSignInError.unavailable;
    return _DiscordHttp._(bindings, handle);
  }

  final _HttpBindings _bindings;
  final Pointer<Void> _handle;
  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    _bindings.finalizer.detach(this);
    _bindings.close(_handle);
  }

  Future<Map<String, dynamic>> send(Map<String, Object?> request) {
    if (_closed) throw DiscordSignInError.cancelled;
    return _dispatch(_bindings.callAddress, _handle.address, request);
  }
}

/// One cancellable image read, separate from the login ticket. The
/// native side accepts only a previously projected image path shape.
final class DiscordImageRead {
  final _ticket = _DiscordHttp();
  void close() => _ticket.close();

  Future<({Uint8List? bytes, Duration? retry})> load({
    required String owner,
    required String source,
    String? guild,
  }) async {
    final result = await _ticket.send({
      'path': 'picture',
      'expected': owner,
      'guild': ?guild,
      'source': source,
    });
    final retry = result['seconds'];
    if (result['error'] == 'rateLimited' && retry is int && retry > 0) {
      return (bytes: null, retry: Duration(seconds: retry));
    }
    return (bytes: result['ok'] as Uint8List?, retry: null);
  }
}

final class _HttpBindings {
  _HttpBindings._(DynamicLibrary library)
    : callAddress = library.lookup<NativeFunction<_Call>>(_callName).address,
      open = library.lookupFunction<_Open, _Open>(
        'conest_discord_http_open_v1',
      ),
      close = library.lookupFunction<_Close, void Function(Pointer<Void>)>(
        'conest_discord_http_close_v1',
      ),
      finalizer = NativeFinalizer(
        library.lookup<NativeFunction<_Close>>('conest_discord_http_close_v1'),
      );

  final int callAddress;
  final _Open open;
  final void Function(Pointer<Void>) close;
  final NativeFinalizer finalizer;

  static _HttpBindings? load() {
    for (final path in conestNativeLibraryCandidates()) {
      final DynamicLibrary library;
      try {
        library = DynamicLibrary.open(path);
      } on ArgumentError {
        continue;
      }
      if (!library.providesSymbol(_callName) ||
          !library.providesSymbol('conest_discord_http_open_v1') ||
          !library.providesSymbol('conest_discord_http_close_v1')) {
        return null;
      }
      return _HttpBindings._(library);
    }
    return null;
  }
}

// Keep the isolate closure outside the owner. It must not capture a
// finalizer, browser listener or the account's persistence callbacks.
Future<Map<String, dynamic>> _dispatch(
  int callAddress,
  int handle,
  Map<String, Object?> request,
) => Isolate.run(
  () => _invoke(callAddress, handle, request),
  debugName: 'Conest Discord',
);

Map<String, dynamic> _invoke(
  int callAddress,
  int handle,
  Map<String, Object?> request,
) {
  // Use the owning library's entry point. Opening it for every short
  // worker would take an extra dynamic loader reference per operation.
  final invoke = Pointer<NativeFunction<_Call>>.fromAddress(
    callAddress,
  ).asFunction<_Invoke>();
  final input = utf8.encode(jsonEncode(request));
  if (input.length > 16 * 1024) return {'error': 'invalid'};
  return using((arena) {
    final source = arena<Uint8>(input.length);
    final output = arena<Uint8>(_outputLimit);
    final bytes = source.asTypedList(input.length);
    bytes.setAll(0, input);
    input.fillRange(0, input.length, 0);
    final size = invoke(
      Pointer<Void>.fromAddress(handle),
      source,
      bytes.length,
      output,
      _outputLimit,
    );
    bytes.fillRange(0, bytes.length, 0);
    if (size <= 0 || size > _outputLimit) return {'error': 'invalid'};
    final response = output.asTypedList(size);
    try {
      final result = jsonDecode(utf8.decode(response)) as Map<String, dynamic>;
      if (request['path'] == 'picture' && result['ok'] is String) {
        result['ok'] = base64Decode(result['ok'] as String);
      }
      return result;
    } finally {
      response.fillRange(0, size, 0);
    }
  });
}

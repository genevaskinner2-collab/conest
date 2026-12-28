import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Lets dart:io parse the same HTTP protocol on both a dedicated listener
/// and connections already accepted on the LAN messaging port. No second
/// TCP connection, proxy buffers or second trip through the network stack.
final class LanIngress extends StreamView<Socket> implements ServerSocket {
  factory LanIngress(ServerSocket direct) {
    final connections = StreamController<Socket>(sync: true);
    direct.listen(
      connections.add,
      onError: connections.addError,
      onDone: connections.close,
    );
    return LanIngress._(direct, connections);
  }

  LanIngress._(this._direct, this._connections) : super(_connections.stream);

  final ServerSocket _direct;
  final StreamController<Socket> _connections;

  /// The messaging listener owns and closes [socket] when this returns.
  /// Its stream includes the prefix that identified the HTTP request.
  Future<void> serveShared(Socket socket, Stream<Uint8List> input) async {
    if (!_connections.hasListener || _connections.isClosed) return;
    _connections.add(_SharedSocket(socket, input));
    await socket.done;
  }

  @override
  InternetAddress get address => _direct.address;
  @override
  int get port => _direct.port;
  @override
  Future<ServerSocket> close() => _direct.close();
}

/// Replays the sniffed prefix via the single-subscription input stream.
/// Everything else, including peer identity for rate limits and connection
/// shutdown, belongs to the original socket.
final class _SharedSocket extends StreamView<Uint8List> implements Socket {
  _SharedSocket(this._socket, Stream<Uint8List> input) : super(input);

  final Socket _socket;

  @override
  InternetAddress get address => _socket.address;
  @override
  InternetAddress get remoteAddress => _socket.remoteAddress;
  @override
  int get port => _socket.port;
  @override
  int get remotePort => _socket.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _socket.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) =>
      _socket.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _socket.setRawOption(option);
  @override
  Encoding get encoding => _socket.encoding;
  @override
  set encoding(Encoding value) => _socket.encoding = value;
  @override
  void add(List<int> data) => _socket.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _socket.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _socket.addStream(stream);
  @override
  void write(Object? object) => _socket.write(object);
  @override
  void writeln([Object? object = '']) => _socket.writeln(object);
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _socket.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _socket.writeCharCode(charCode);
  @override
  Future<void> flush() => _socket.flush();
  @override
  Future<void> close() => _socket.close();
  @override
  Future<void> get done => _socket.done;
  @override
  void destroy() => _socket.destroy();
}

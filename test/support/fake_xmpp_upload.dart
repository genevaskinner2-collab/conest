import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

/// Separate single-use clients. No network connection is ever created.
class FakeXmppUpload extends HttpOverrides {
  int putStatus = HttpStatus.created;
  int getStatus = HttpStatus.ok;
  int opened = 0;
  int closed = 0;
  int puts = 0;
  int gets = 0;
  Uint8List? stored;
  Uri? putUrl;
  Uri? getUrl;
  Map<String, String> putHeaders = const {};
  Map<String, String> getHeaders = const {};
  Completer<void>? waitBeforePut;
  Completer<void>? waitAfterPut;
  Completer<void>? waitAfterGet;
  final opening = Completer<void>();
  final submitted = Completer<void>();
  final reading = Completer<void>();

  Future<T> run<T>(Future<T> Function() body) =>
      HttpOverrides.runWithHttpOverrides(body, this);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    opened++;
    return _Client(this);
  }
}

class _Headers extends Fake implements HttpHeaders {
  final fields = <String, String>{};

  @override
  ContentType? contentType;

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    fields[name.toLowerCase()] = value.toString();
  }
}

class _Client extends Fake implements HttpClient {
  _Client(this.server);
  final FakeXmppUpload server;
  bool _closed = false;
  bool _used = false;

  @override
  bool autoUncompress = true;

  void _start(Uri url) {
    if (_closed || _used || autoUncompress || url.scheme != 'https') {
      throw StateError('Expected a dedicated HTTPS client');
    }
    _used = true;
  }

  @override
  Future<HttpClientRequest> putUrl(Uri url) async {
    _start(url);
    server.putUrl = url;
    if (!server.opening.isCompleted) server.opening.complete();
    if (server.waitBeforePut case final gate?) await gate.future;
    return _Request(server, true);
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    _start(url);
    server.getUrl = url;
    return _Request(server, false);
  }

  @override
  void close({bool force = false}) {
    if (_closed || !force) throw StateError('Unexpected HTTP close');
    _closed = true;
    server.closed++;
  }
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.server, this.upload);
  final FakeXmppUpload server;
  final bool upload;

  @override
  final _Headers headers = _Headers();
  @override
  int contentLength = -1;
  @override
  bool persistentConnection = true;
  @override
  bool followRedirects = true;

  @override
  void add(List<int> data) {
    if (!upload ||
        persistentConnection ||
        followRedirects ||
        headers.contentType?.mimeType != 'application/octet-stream' ||
        data.length != contentLength) {
      throw StateError('Unexpected PUT configuration');
    }
    server.puts++;
    server.putHeaders = Map.of(headers.fields);
    server.stored = Uint8List.fromList(data);
    if (!server.submitted.isCompleted) server.submitted.complete();
  }

  @override
  Future<HttpClientResponse> close() async {
    if (followRedirects) throw StateError('Unexpected redirect');
    if (upload) {
      if (server.waitAfterPut case final gate?) await gate.future;
      return _Response(server.putStatus, null);
    }
    server.gets++;
    server.getHeaders = Map.of(headers.fields);
    if (!server.reading.isCompleted) server.reading.complete();
    if (server.waitAfterGet case final gate?) await gate.future;
    return _Response(server.getStatus, server.stored);
  }
}

class _Response extends Fake implements HttpClientResponse {
  _Response(this.statusCode, this.bytes);
  final Uint8List? bytes;

  @override
  final int statusCode;
  @override
  int get contentLength => bytes?.length ?? -1;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> data)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final body = bytes ?? (throw StateError('Unexpected PUT body read'));
    return Stream<List<int>>.value(body).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

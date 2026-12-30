part of 'discord_account.dart';

/// One explicit CDN read. The account cancels it on a switch, refresh,
/// or disconnect. This HTTP client never has a browser or API credential.
final class DiscordPictureRequest {
  DiscordPictureRequest._(
    this._account,
    this._owner,
    this._directory,
    this._path,
    this._guild,
    this.banner,
    this.window,
  );

  final DiscordAccount _account;
  final Object _owner;
  final DiscordDirectory _directory;
  final String _path;
  final String? _guild;
  final bool banner;
  final Duration? window;
  HttpClient? _transport;
  DiscordImageRead? _native;
  bool _started = false;
  int get edge => banner ? 512 : 128;
  int get _limit => edge * 1024;

  bool get _current =>
      identical(_account._picture, this) &&
      identical(_account.incarnation, _owner) &&
      identical(_account.directory, _directory) &&
      _account.canConnect() &&
      switch (_account._active) {
        DiscordImageLifetime session =>
          session.remainingAccess(_directory) != null,
        _ => true,
      };

  void cancel() {
    if (identical(_account._picture, this)) _account._picture = null;
    _native?.close();
    _native = null;
    _transport?.close(force: true);
    _transport = null;
  }

  Future<Uint8List?> load() async {
    if (_started) return null;
    _started = true;
    try {
      if (!_current) return null;
      if (DiscordDirectory.features.nativePictures &&
          HttpOverrides.current == null) {
        final image = _native = DiscordImageRead();
        final result = await image
            .load(owner: _directory.userId, guild: _guild, source: _path)
            .timeout(const Duration(seconds: 15));
        if (!_current) return null;
        if (result.retry case final delay?) {
          _account._pictureRetry = _account._clock.elapsed + delay;
        }
        return result.bytes;
      }
      // Explicit application networking overrides and older native builds.
      final http = _transport = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8)
        ..userAgent = 'Conest (https://github.com/glitch-228/conest, images)';
      return await _read(http).timeout(const Duration(seconds: 12));
    } catch (_) {
      return null;
    } finally {
      cancel();
    }
  }

  Future<Uint8List?> _read(HttpClient http) async {
    final url = Uri.https('cdn.discordapp.com', _path, {'size': '$edge'});
    final request = await http.openUrl('GET', url);
    if (!_current) return null;
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'image/png');
    final response = await request.close();
    if (!_current) return null;
    if (response.statusCode == HttpStatus.tooManyRequests) {
      final failure = DiscordGrant.failure(
        status: response.statusCode,
        exchange: false,
        header: double.tryParse(
          response.headers['retry-after']?.firstOrNull ?? '',
        ),
        body: null,
      );
      if (failure.retryAfter case final delay?) {
        _account._pictureRetry = _account._clock.elapsed + delay;
      }
      return null;
    }
    if (response.statusCode != HttpStatus.ok ||
        response.contentLength > _limit ||
        response.headers.contentType?.mimeType != 'image/png') {
      return null;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (!_current || bytes.length + chunk.length > _limit) return null;
      bytes.add(chunk);
    }
    if (!_current || bytes.length < 33) return null;
    final result = bytes.takeBytes();
    return DiscordDirectory.acceptsPicture(result, banner: banner)
        ? result
        : null;
  }
}

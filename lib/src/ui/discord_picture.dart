part of 'discord_directory_screen.dart';

/// Decode into a route-owned frame instead of Flutter's shared image cache.
class _Picture extends StatefulWidget {
  const _Picture({
    required super.key,
    required this.account,
    required this.owner,
    required this.directory,
    required this.visible,
    this.guild,
    this.membership,
    this.banner = false,
  });
  final DiscordAccount account;
  final Object owner;
  final DiscordDirectory directory;
  final DiscordGuild? guild;
  final DiscordMembership? membership;
  final bool banner;
  final bool Function() visible;

  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> with WidgetsBindingObserver {
  DiscordPictureRequest? _request;
  ui.Image? _frame;
  Timer? _expiry;
  bool _failed = false;
  bool get _active =>
      mounted &&
      identical(widget.account.incarnation, widget.owner) &&
      identical(widget.account.directory, widget.directory) &&
      widget.account.canConnect();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void _clear() {
    _expiry?.cancel();
    _expiry = null;
    _request?.cancel();
    _request = null;
    _frame?.dispose();
    _frame = null;
    _failed = false;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clear();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && state != AppLifecycleState.resumed) setState(_clear);
  }

  Future<void> _show() async {
    if (!_active || !widget.visible() || _request != null || _frame != null) {
      return;
    }
    final request = widget.account.picture(
      widget.owner,
      widget.directory,
      guild: widget.guild,
      membership: widget.membership,
      banner: widget.banner,
    );
    if (request == null) {
      setState(() => _failed = true);
      return;
    }
    if (request.window case final remaining?) {
      _expiry = Timer(remaining, () {
        if (mounted) setState(_clear);
      });
    }
    setState(() {
      _request = request;
      _failed = false;
    });
    bool active() =>
        _active && identical(request, _request) && widget.visible();
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      final bytes = await request.load();
      if (bytes == null || !active()) return;
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      if (!active()) return;
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (!active() ||
          descriptor.width > request.edge ||
          descriptor.height > request.edge) {
        return;
      }
      codec = await descriptor.instantiateCodec();
      if (!active() || codec.frameCount != 1) return;
      final frame = await codec.getNextFrame();
      if (!active()) {
        frame.image.dispose();
        return;
      }
      _frame = frame.image;
    } catch (_) {
      // Never show a raw request URL or decoder error.
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
      if (mounted && identical(request, _request)) {
        setState(() {
          _request = null;
          _failed = _frame == null;
          if (_failed) _expiry?.cancel();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_active) return const SizedBox.shrink();
    final (id, title) = switch ((
      widget.banner,
      widget.membership != null,
      widget.guild != null,
    )) {
      (false, true, _) => ('discord-member-avatar', 'Server profile photo'),
      (true, true, _) => ('discord-member-banner', 'Server profile banner'),
      (false, false, false) => ('discord-avatar', 'Profile photo'),
      (true, false, false) => ('discord-avatar-banner', 'Profile banner'),
      (false, false, true) => ('discord-server-icon', 'Server icon'),
      (true, false, true) => ('discord-server-banner', 'Server banner'),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_frame case final image?)
          Semantics(
            label: title,
            image: true,
            child: widget.banner
                ? ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 360,
                      maxHeight: 148,
                    ),
                    child: RawImage(image: image, fit: BoxFit.contain),
                  )
                : ClipOval(
                    child: RawImage(
                      image: image,
                      width: 96,
                      height: 96,
                      fit: BoxFit.cover,
                    ),
                  ),
          ),
        TextButton.icon(
          key: ValueKey(id),
          onPressed: _request != null || _frame != null
              ? () => setState(_clear)
              : widget.account.busy
              ? null
              : _show,
          icon: Icon(
            _request != null || _frame != null
                ? Icons.close
                : Icons.image_outlined,
          ),
          label: Text(
            _request != null
                ? 'Cancel'
                : _frame != null
                ? 'Hide image'
                : 'Load ${title.toLowerCase()}',
          ),
        ),
        if (_failed)
          Text(
            widget.membership == null
                ? '$title unavailable.'
                : '$title unavailable. Try refreshing your membership.',
          ),
      ],
    );
  }
}

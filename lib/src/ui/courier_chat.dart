import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../app_locales.dart';
import '../chat_day_separator.dart';
import '../conest_theme.dart';
import 'bubble_selection_area.dart';
import 'composer_keys.dart';
import 'seal_avatar.dart';

const courierHistoryInsets = EdgeInsets.symmetric(horizontal: 10, vertical: 6);
const courierBubbleInsets = EdgeInsetsDirectional.fromSTEB(11, 6, 9, 6);
const courierComposerInsets = EdgeInsets.symmetric(horizontal: 4, vertical: 3);

InputDecoration chatComposerDecoration({
  bool courier = true,
  required ConestPalette palette,
  required String hintText,
  int? hintMaxLines,
}) {
  if (!courier) return InputDecoration(hintText: hintText);
  return InputDecoration(
    hintText: hintText,
    hintMaxLines: hintMaxLines,
    contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 12),
    filled: false,
    hintStyle: TextStyle(color: palette.inkSoft, letterSpacing: 0),
    border: InputBorder.none,
    enabledBorder: InputBorder.none,
    disabledBorder: InputBorder.none,
    focusedBorder: InputBorder.none,
  );
}

extension ConversationColors on ConestPalette {
  Color sentFill(bool courier) => courier
      ? Color.alphaBlend(primary.withValues(alpha: isLight ? .19 : .16), panel)
      : outboundBubble;

  Color sentText(bool courier) => courier ? ink : outboundText;

  Color sentMeta(bool courier) => !courier
      ? outboundMeta
      : usingDynamicColor
      ? ink.withValues(alpha: .82)
      : primaryInk;
}

/// The same header embeds in Conest conversations and in routed provider
/// screens. An extension supplies only the actions and status it supports.
class CourierChatHeader extends StatelessWidget implements PreferredSizeWidget {
  const CourierChatHeader({
    super.key,
    required this.palette,
    required this.title,
    required this.subtitle,
    required this.seed,
    this.avatar,
    this.badge,
    this.status,
    this.online = false,
    this.toolbarHeight = 64,
    this.onDetails,
    this.onBack,
    this.actions = const [],
  });

  final ConestPalette palette;
  final String title;
  final String subtitle;
  final String seed;
  final Widget? avatar;
  final Widget? badge;
  final Widget? status;
  final bool online;
  final double toolbarHeight;
  final VoidCallback? onDetails;
  final VoidCallback? onBack;
  final List<Widget> actions;

  @override
  Size get preferredSize => Size.fromHeight(toolbarHeight);

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Material(
      color: onBack == null ? palette.panel : palette.panelStrong,
      child: SafeArea(
        bottom: false,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 60),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                if (onBack != null)
                  IconButton(
                    tooltip: l10nOf(context).actionBack,
                    onPressed: onBack,
                    color: palette.ink,
                    icon: const Icon(Icons.arrow_back),
                  ),
                SizedBox(width: onBack == null ? 16 : 4),
                Expanded(
                  child: InkWell(
                    onTap: onDetails,
                    child: Row(
                      children: [
                        SizedBox.square(
                          dimension: 40,
                          child: chatAvatar(
                            avatar: avatar,
                            seed: seed,
                            palette: palette,
                            size: 40,
                            label: title,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: text.titleMedium?.copyWith(
                                        fontWeight: FontWeight.w600,
                                        color: palette.ink,
                                      ),
                                    ),
                                  ),
                                  if (badge != null) ...[
                                    const SizedBox(width: 4),
                                    badge!,
                                  ],
                                ],
                              ),
                              if (status != null || subtitle.isNotEmpty)
                                DefaultTextStyle(
                                  style: (text.bodySmall ?? const TextStyle())
                                      .copyWith(
                                        color: online
                                            ? palette.primaryInk
                                            : palette.inkSoft,
                                        fontSize: 13,
                                        letterSpacing: 0,
                                      ),
                                  overflow: TextOverflow.ellipsis,
                                  maxLines: 1,
                                  child: status ?? Text(subtitle),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                ...actions,
                if (actions.isEmpty) const SizedBox(width: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

CourierChatHeader courierRoomHeader(
  BuildContext context, {
  required String title,
  required String network,
  required String seed,
  ConestPalette? palette,
  Widget? avatar,
  Widget? badge,
  Widget? status,
  List<Widget> actions = const [],
}) {
  final scaler = MediaQuery.textScalerOf(context);
  // A routed header has a fixed height contract with Scaffold. Reserve both
  // lines at the system text size, including a little space for font leading.
  final toolbarHeight = math.max(
    64.0,
    18 + scaler.scale(16) * 1.6 + scaler.scale(13) * 1.5,
  );
  return CourierChatHeader(
    toolbarHeight: toolbarHeight,
    palette: palette ?? ConestPalette.of(context),
    title: title,
    subtitle: network,
    seed: seed,
    avatar: avatar,
    badge: badge,
    status: status,
    onBack: Navigator.canPop(context)
        ? () => Navigator.maybePop(context)
        : null,
    actions: actions,
  );
}

/// Keep the same send guard for the button, keyboard shortcuts and IME.
/// Providers own their controller, attachment affordances and draft lifetime.
class CourierComposer extends StatelessWidget {
  const CourierComposer({
    super.key,
    required this.controller,
    required this.onSend,
    this.hint,
    this.palette,
    this.fieldKey,
    this.sendKey,
    this.enabled = true,
    this.onChanged,
    this.busy = false,
    this.sendTooltip,
    this.textInputAction,
    this.leading = const [],
    this.trailing = const [],
  });

  final TextEditingController controller;
  final VoidCallback? onSend;
  final String? hint;
  final Key? fieldKey;
  final Key? sendKey;
  final ConestPalette? palette;
  final bool enabled;
  final ValueChanged<String>? onChanged;
  final bool busy;
  final String? sendTooltip;
  final TextInputAction? textInputAction;
  final List<Widget> leading;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final colors = palette ?? ConestPalette.of(context);
    final send = enabled && !busy ? onSend : null;
    return Container(
      padding: courierComposerInsets,
      decoration: BoxDecoration(
        color: colors.panel,
        border: Border(top: BorderSide(color: colors.stroke)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            ...leading,
            Expanded(
              child: ComposerKeys(
                controller: controller,
                onSend: () => send?.call(),
                child: TextField(
                  key: fieldKey,
                  controller: controller,
                  minLines: 1,
                  maxLines: 5,
                  enabled: enabled,
                  decoration: chatComposerDecoration(
                    palette: colors,
                    hintText: hint ?? l10nOf(context).uiMessage68F414,
                  ),
                  onChanged: onChanged,
                  textInputAction: textInputAction,
                  onSubmitted: send == null ? null : (_) => send(),
                ),
              ),
            ),
            ...trailing,
            courierSendButton(
              context,
              key: sendKey,
              onPressed: send,
              tooltip: sendTooltip,
              palette: colors,
              busy: busy,
            ),
          ],
        ),
      ),
    );
  }
}

IconButton courierSendButton(
  BuildContext context, {
  required VoidCallback? onPressed,
  Key? key,
  String? tooltip,
  ConestPalette? palette,
  bool busy = false,
  IconData icon = Icons.send,
}) {
  final colors = palette ?? ConestPalette.of(context);
  return IconButton.filled(
    key: key,
    tooltip: tooltip ?? l10nOf(context).composerSend,
    style: IconButton.styleFrom(
      backgroundColor: colors.primary,
      foregroundColor: colors.onPrimary,
    ),
    onPressed: onPressed,
    icon: busy
        ? const SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : Icon(icon, size: 22),
  );
}

/// Layout only. Receipt data, trust indicators and attachment actions belong
/// to the provider. A timestamp must never imply delivery or verification.
class CourierRoomBubble extends StatelessWidget {
  const CourierRoomBubble({
    super.key,
    required this.outgoing,
    required this.time,
    required this.child,
    this.sender,
    this.previousTime,
    this.palette,
    this.trailing = const [],
    this.onMenu,
    this.unread = false,
    this.plainText = false,
    this.bubbleKey,
    this.contentKey,
  });

  final bool outgoing;
  final DateTime time;
  final DateTime? previousTime;
  final Widget child;
  final String? sender;
  final ConestPalette? palette;
  final List<Widget> trailing;
  final VoidCallback? onMenu;
  final bool unread;
  final bool plainText;
  final Key? bubbleKey;

  /// Keep the row anchor stable, but clear a touch selection when an edit or
  /// redaction replaces its content (the next hold opens message actions).
  final Key? contentKey;

  @override
  Widget build(BuildContext context) {
    final colors = palette ?? ConestPalette.of(context);
    final theme = Theme.of(context);
    final text = theme.textTheme;
    final meta = outgoing ? colors.sentMeta(true) : colors.inboundMeta;
    final body = BubbleWithReceipt(
      plainText: plainText,
      content: DefaultTextStyle.merge(
        style: text.bodyLarge?.copyWith(
          color: outgoing ? colors.sentText(true) : colors.inboundText,
          height: 1.3,
          letterSpacing: 0,
        ),
        child: _RoomBody(key: contentKey, onMenu: onMenu, child: child),
      ),
      receipt: DefaultTextStyle.merge(
        style: text.labelSmall?.copyWith(color: meta, letterSpacing: 0),
        child: IconTheme.merge(
          data: IconThemeData(color: meta),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 4,
            children: [Text(chatMessageTime(context, time)), ...trailing],
          ),
        ),
      ),
    );
    Widget bubble = Container(
      key: bubbleKey,
      constraints: BoxConstraints(
        maxWidth: math.min(560, MediaQuery.sizeOf(context).width * .80),
      ),
      margin: const EdgeInsets.only(bottom: 7),
      padding: courierBubbleInsets,
      decoration: BoxDecoration(
        color: outgoing ? colors.sentFill(true) : colors.inboundBubble,
        borderRadius: BorderRadiusDirectional.only(
          topStart: const Radius.circular(15),
          topEnd: const Radius.circular(15),
          bottomStart: Radius.circular(outgoing ? 15 : 2),
          bottomEnd: Radius.circular(outgoing ? 2 : 15),
        ),
        border: outgoing
            ? null
            : Border.all(
                color: unread
                    ? colors.unread.withValues(alpha: .55)
                    : colors.border,
              ),
      ),
      child: sender == null
          ? body
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  sender!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.labelSmall?.copyWith(
                    color: colors.primaryInk,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                body,
              ],
            ),
    );
    if (onMenu != null) {
      final touch =
          theme.platform == TargetPlatform.android ||
          theme.platform == TargetPlatform.iOS;
      bubble = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: touch ? onMenu : null,
        onLongPress: onMenu,
        onSecondaryTap: onMenu,
        child: bubble,
      );
    }
    final row = Align(
      alignment: outgoing
          ? AlignmentDirectional.centerEnd
          : AlignmentDirectional.centerStart,
      child: bubble,
    );
    if (previousTime != null && sameChatDay(previousTime!, time)) return row;
    return Column(
      children: [
        ChatDaySeparator(
          timestamp: time,
          background: colors.panel2,
          foreground: colors.inkSoft,
        ),
        row,
      ],
    );
  }
}

/// Keep the first press on the message, including the letters. A second
/// press can select words without putting the sender or timestamp on the
/// clipboard. Desktops retain ordinary click-and-drag text selection.
class _RoomBody extends StatefulWidget {
  const _RoomBody({super.key, required this.child, required this.onMenu});

  final Widget child;
  final VoidCallback? onMenu;

  @override
  State<_RoomBody> createState() => _RoomBodyState();
}

class _RoomBodyState extends State<_RoomBody> {
  bool _selected = false;

  @override
  Widget build(BuildContext context) {
    final platform = Theme.of(context).platform;
    if (platform != TargetPlatform.android && platform != TargetPlatform.iOS) {
      return SelectionArea(child: widget.child);
    }
    if (!_selected) {
      return GestureDetector(
        behavior: HitTestBehavior.deferToChild,
        onLongPress: () {
          setState(() => _selected = true);
          widget.onMenu?.call();
        },
        child: widget.child,
      );
    }
    return TapRegion(
      onTapOutside: (_) {
        if (ModalRoute.isCurrentOf(context) == true) {
          setState(() => _selected = false);
        }
      },
      child: ColoredBox(
        color: Theme.of(context).colorScheme.primary.withValues(alpha: .13),
        child: SelectionArea(child: widget.child),
      ),
    );
  }
}

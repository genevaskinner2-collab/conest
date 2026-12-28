import 'package:flutter/material.dart';

/// One responsive route for all Courier drawer destinations. Small decisions
/// (confirmations, pickers, menus) remain local to the page that opened them.
Future<T?> openCourierPage<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  required Color backgroundColor,
  bool split = false,
}) {
  Widget page(BuildContext context) => _CourierPage(
    split: split,
    backgroundColor: backgroundColor,
    child: Builder(builder: builder),
  );

  if (MediaQuery.sizeOf(context).width < 700) {
    return Navigator.of(context).push<T>(MaterialPageRoute<T>(builder: page));
  }
  return showDialog<T>(context: context, builder: page, useSafeArea: false);
}

bool inCourierPage(BuildContext context) =>
    context.findAncestorWidgetOfExactType<_CourierPage>() != null;

class _CourierPage extends StatelessWidget {
  const _CourierPage({
    required this.split,
    required this.backgroundColor,
    required this.child,
  });

  final bool split;
  final Color backgroundColor;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 700;
    final theme = Theme.of(context);
    // Keep the same element tree across resizes so drafts, scroll position
    // and form validation survive moving between a pane and full screen.
    return Dialog(
      key: const ValueKey('courier-destination'),
      insetPadding: wide ? const EdgeInsets.all(24) : EdgeInsets.zero,
      constraints: BoxConstraints(
        maxWidth: wide ? (split ? 944 : 576) : double.infinity,
        maxHeight: wide ? 760 : double.infinity,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(wide ? 12 : 0),
      ),
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      backgroundColor: backgroundColor,
      child: Theme(
        data: theme.copyWith(scaffoldBackgroundColor: backgroundColor),
        child: child,
      ),
    );
  }
}

/// Dialog on desktop, full-screen editing page on narrow Courier layouts.
/// The content keeps ownership of its scrolling and form controllers.
class AdaptiveChatDialog extends StatelessWidget {
  const AdaptiveChatDialog({
    super.key,
    required this.title,
    required this.content,
    this.actions = const [],
    this.scrollable = false,
    this.insetPadding = const EdgeInsets.symmetric(
      horizontal: 40,
      vertical: 24,
    ),
    this.fullscreenOnMobile = false,
    this.fullscreenAppBar,
    this.backgroundColor,
  });
  final Widget title;
  final Widget content;
  final List<Widget> actions;
  final bool scrollable;
  final EdgeInsets insetPadding;
  final bool fullscreenOnMobile;
  final PreferredSizeWidget? fullscreenAppBar;
  final Color? backgroundColor;

  @override
  Widget build(BuildContext context) {
    final destination = inCourierPage(context);
    if (!destination &&
        (!fullscreenOnMobile || MediaQuery.sizeOf(context).width >= 700)) {
      return AlertDialog(
        backgroundColor: backgroundColor,
        title: title,
        content: content,
        actions: actions,
        scrollable: scrollable,
        insetPadding: insetPadding,
      );
    }
    final page = Scaffold(
      backgroundColor: backgroundColor,
      appBar:
          fullscreenAppBar ?? AppBar(title: title, leading: const BackButton()),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: SizedBox(width: double.infinity, child: content),
              ),
            ),
            if (actions.isNotEmpty) ...[
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: OverflowBar(
                  alignment: MainAxisAlignment.end,
                  spacing: 8,
                  overflowSpacing: 4,
                  children: actions,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    return destination ? page : Dialog.fullscreen(child: page);
  }
}

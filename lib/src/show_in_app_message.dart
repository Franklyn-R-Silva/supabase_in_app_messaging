import 'dart:async';

// material_ui needs Flutter 3.47; material.dart stays while the floor is 3.32.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'in_app_message.dart';

/// Builds a message's content in place of the default for its layout.
///
/// Return null to keep the default for this message. Call `close` with the
/// button the user tapped, or with null to dismiss.
typedef InAppMessageBuilder =
    Widget? Function(
      BuildContext context,
      InAppMessage message,
      void Function(InAppMessageButton? button) close,
    );

/// Shows [message] over the current screen: a banner at the top, a modal
/// dialog in the middle, or a card at the bottom. Called during a build, as
/// from `initState`, it shows it once that frame is done.
///
/// Completes with the button the user tapped, or with null when the message
/// was dismissed without one: swiped away (banner and card), the back button,
/// a tap outside it, or its navigator going away. Any button closes the
/// message; a button with a url then hands it to [onUrl], which opens it. An
/// error [onUrl] throws goes to [FlutterError.reportError].
///
/// The defaults follow `Theme.of(context)`. [builder] replaces the content of
/// any layout; the position, safe area, maximum width, dismissal and the
/// announcement to screen readers stay.
Future<InAppMessageButton?> showInAppMessage(
  BuildContext context,
  InAppMessage message, {
  ValueChanged<String>? onUrl,
  InAppMessageBuilder? builder,
}) async {
  // A push during a build (a trigger from initState) asserts: wait for the
  // frame to end. runApp first builds the tree outside a frame; the context
  // has no render object yet then.
  if (SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks ||
      context.findRenderObject() == null) {
    await SchedulerBinding.instance.endOfFrame;
    if (!context.mounted) return null;
  }
  // A navigator disposed with the message on it never completes its route:
  // null then, or the caller waits forever.
  final gone = Completer<InAppMessageButton?>();
  final button = await Future.any([
    showGeneralDialog<InAppMessageButton>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      // A banner keeps the screen under it as it is.
      barrierColor: message.layout == InAppMessageLayout.banner
          ? Colors.transparent
          : Theme.of(context).dialogTheme.barrierColor ?? Colors.black54,
      pageBuilder: (_, _, _) => _InAppMessageView(message, builder, gone),
    ),
    gone.future,
  ]);
  final url = button?.url;
  if (url != null) {
    try {
      onUrl?.call(url);
    } catch (error, stack) {
      // Reported, not thrown: the button was tapped, and the click counts.
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'supabase_in_app_messaging',
          context: ErrorDescription('while handing a url to onUrl'),
        ),
      );
    }
  }
  return button;
}

class _InAppMessageView extends StatefulWidget {
  const _InAppMessageView(this.message, this.builder, this.gone);

  final InAppMessage message;
  final InAppMessageBuilder? builder;
  // Completed with null when the message leaves the tree.
  final Completer<InAppMessageButton?> gone;

  @override
  State<_InAppMessageView> createState() => _InAppMessageViewState();
}

class _InAppMessageViewState extends State<_InAppMessageView> {
  @override
  void dispose() {
    if (!widget.gone.isCompleted) widget.gone.complete();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final _InAppMessageView(:message, :builder) = widget;
    void close(InAppMessageButton? button) {
      // A second call, or one after another route covered the message, must
      // not pop the app's own route; one after it left the tree, not throw.
      if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
        Navigator.of(context).pop(button);
      }
    }

    final layout = message.layout;
    Widget child =
        builder?.call(context, message, close) ??
        _DefaultContent(message, close);
    if (layout != InAppMessageLayout.modal) {
      child = Dismissible(
        key: ValueKey(message.id),
        direction: layout == InAppMessageLayout.banner
            ? DismissDirection.up
            : DismissDirection.down,
        // Null: the route pops right away, so the dismissed widget is never
        // rebuilt (Dismissible asserts on that).
        resizeDuration: null,
        onDismissed: (_) => close(null),
        child: child,
      );
    }
    return Material(
      type: MaterialType.transparency,
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.all(layout == InAppMessageLayout.modal ? 24 : 8),
          child: Align(
            alignment: switch (layout) {
              InAppMessageLayout.banner => Alignment.topCenter,
              InAppMessageLayout.modal => Alignment.center,
              InAppMessageLayout.card => Alignment.bottomCenter,
            },
            child: ConstrainedBox(
              // Tablets and landscape: a readable width, not the whole screen.
              constraints: const BoxConstraints(maxWidth: 560),
              child: Semantics(
                scopesRoute: true,
                namesRoute: true,
                explicitChildNodes: true,
                label: message.title,
                child: child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DefaultContent extends StatelessWidget {
  const _DefaultContent(this.message, this.close);

  final InAppMessage message;
  final void Function(InAppMessageButton? button) close;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final banner = message.layout == InAppMessageLayout.banner;
    final imageUrl = message.imageUrl;
    final image = imageUrl == null
        ? null
        : Image.network(
            imageUrl,
            fit: BoxFit.cover,
            excludeFromSemantics: true,
            // Offline and not warmed by a fetch: shown without it.
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          );
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(message.title, style: textTheme.titleMedium),
        if (message.body.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(message.body, style: textTheme.bodyMedium),
        ],
      ],
    );
    // Scrolls when large text or a landscape phone leaves too little room.
    final content = SingleChildScrollView(
      primary: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (image != null && !banner)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 200),
              child: image,
            ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              16,
              16,
              message.buttons.isEmpty ? 16 : 8,
            ),
            child: image != null && banner
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox.square(dimension: 48, child: image),
                      const SizedBox(width: 12),
                      Expanded(child: text),
                    ],
                  )
                : text,
          ),
          if (message.buttons.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: OverflowBar(
                alignment: MainAxisAlignment.end,
                overflowAlignment: OverflowBarAlignment.end,
                spacing: 8,
                children: [
                  for (final button in message.buttons)
                    TextButton(
                      onPressed: () => close(button),
                      child: Text(button.text),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
    return message.layout == InAppMessageLayout.modal
        ? Dialog(
            insetPadding: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: content,
          )
        : Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: content,
          );
  }
}

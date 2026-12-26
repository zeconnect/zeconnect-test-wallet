/// The wait before a button that pays or pairs takes a tap.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'zeconnect_handoff.dart' show kZeconnectHandoffChannelName;

/// Android: while a button that pays or pairs is on a screen, no other app's
/// window may cover this wallet's and leave the button to be tapped
/// (ZeconnectPairHandler `approvalShown`). iOS lets no app draw over another.
abstract final class _Uncovered {
  static int _shown = 0;

  static void enter() {
    if (_shown++ == 0) unawaited(_tell(true));
  }

  static void leave() {
    if (--_shown == 0) unawaited(_tell(false));
  }

  static Future<void> _tell(bool shown) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await const MethodChannel(
        kZeconnectHandoffChannelName,
      ).invokeMethod<void>('approvalShown', {'shown': shown});
    } on MissingPluginException {
      // A runner without the channel.
    } on PlatformException catch (e) {
      debugPrint('zeconnect: overlays not kept off: ${e.code}');
    }
  }
}

/// Gives [builder] the live [onPressed] only once the button has been live,
/// on a fully opened and uncovered screen, for [armsAfter]; null until then.
/// A tap aimed at what the screen showed before therefore approves nothing:
/// the wait starts again whenever [onPressed] turns non-null, [action]
/// changes, the screen is uncovered, or the app comes back to the front.
class ConsentWait extends StatefulWidget {
  const ConsentWait({
    super.key,
    required this.action,
    required this.onPressed,
    required this.builder,
  });

  /// Names what the button does.
  final Object? action;
  final VoidCallback? onPressed;
  final Widget Function(BuildContext context, VoidCallback? onPressed) builder;

  static const armsAfter = Duration(milliseconds: 800);

  @override
  State<ConsentWait> createState() => _ConsentWaitState();
}

class _ConsentWaitState extends State<ConsentWait>
    with SingleTickerProviderStateMixin {
  /// Runs while the button waits. Preserved, so reduced motion does not
  /// shorten it.
  late final AnimationController _wait =
      AnimationController(
        vsync: this,
        duration: ConsentWait.armsAfter,
        animationBehavior: AnimationBehavior.preserve,
      )..addStatusListener((status) {
        if (status.isCompleted) setState(() {});
      });
  late final AppLifecycleListener _lifecycle;
  ModalRoute<Object?>? _route;

  @override
  void initState() {
    super.initState();
    _Uncovered.enter();
    _lifecycle = AppLifecycleListener(onResume: () => setState(_restart));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route != _route) {
      _route?.animation?.removeStatusListener(_onRoute);
      _route = route;
      route?.animation?.addStatusListener(_onRoute);
    }
    _update();
  }

  @override
  void didUpdateWidget(ConsentWait old) {
    super.didUpdateWidget(old);
    if (widget.action != old.action) _wait.reset();
    _update();
  }

  @override
  void dispose() {
    _Uncovered.leave();
    _route?.animation?.removeStatusListener(_onRoute);
    _lifecycle.dispose();
    _wait.dispose();
    super.dispose();
  }

  void _onRoute(AnimationStatus _) => setState(_update);

  void _restart() {
    _wait.reset();
    _update();
  }

  /// Runs the wait while the button can be seen and is live; resets it
  /// otherwise.
  void _update() {
    final route = _route;
    final open =
        route == null ||
        (route.isCurrent && (route.animation?.isCompleted ?? true));
    if (!open || widget.onPressed == null) {
      _wait.reset();
    } else if (_wait.isDismissed) {
      _wait.forward();
    }
  }

  /// A screen reader hears whether the button takes a tap yet.
  @override
  Widget build(BuildContext context) {
    final onPressed = _wait.isCompleted ? widget.onPressed : null;
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: onPressed != null,
        child: widget.builder(context, onPressed),
      ),
    );
  }
}

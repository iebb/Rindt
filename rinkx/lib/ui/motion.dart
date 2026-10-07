import 'package:flutter/cupertino.dart';

Duration uiMotionDuration(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : const Duration(milliseconds: 160);

Duration iosMotionDuration(BuildContext context, {int milliseconds = 240}) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : Duration(milliseconds: milliseconds);

/// Keeps the outgoing surface visible briefly, but never interactive.
class IosContentTransition extends StatelessWidget {
  const IosContentTransition({
    super.key,
    required this.child,
    this.expand = false,
  });

  final Widget child;
  final bool expand;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: iosMotionDuration(context),
    reverseDuration: iosMotionDuration(context, milliseconds: 180),
    switchInCurve: Curves.easeOutCubic,
    switchOutCurve: Curves.easeInCubic,
    transitionBuilder: (child, animation) => FadeTransition(
      opacity: animation,
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, 0.025),
          end: Offset.zero,
        ).animate(animation),
        child: child,
      ),
    ),
    layoutBuilder: (current, previous) => Stack(
      fit: expand ? StackFit.expand : StackFit.loose,
      alignment: Alignment.center,
      children: [
        for (final child
            in MediaQuery.disableAnimationsOf(context)
                ? const <Widget>[]
                : previous)
          ExcludeFocus(
            child: IgnorePointer(child: ExcludeSemantics(child: child)),
          ),
        ?current,
      ],
    ),
    child: child,
  );
}

/// Animate activation without replacing a tab's navigator, fields or scrolls.
class IosTabTransition extends StatefulWidget {
  const IosTabTransition({
    super.key,
    required this.controller,
    required this.index,
    required this.child,
  });

  final CupertinoTabController controller;
  final int index;
  final Widget child;

  @override
  State<IosTabTransition> createState() => _IosTabTransitionState();
}

class _IosTabTransitionState extends State<IosTabTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation;
  late final Animation<double> _curve;
  late bool _active;
  bool _reduceMotion = false;
  bool _firstAppearance = true;

  @override
  void initState() {
    super.initState();
    _active = widget.controller.index == widget.index;
    _animation = AnimationController(vsync: this, value: 1);
    _curve = _animation.drive(CurveTween(curve: Curves.easeOutCubic));
    widget.controller.addListener(_selectionChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    _animation.duration = iosMotionDuration(context, milliseconds: 220);
    if (_reduceMotion) {
      _animation.value = 1;
    } else if (_firstAppearance && _active && widget.index != 0) {
      _animation.forward(from: 0);
    }
    _firstAppearance = false;
  }

  void _selectionChanged() {
    final active = widget.controller.index == widget.index;
    if (active == _active) return;
    _active = active;
    if (active && !_reduceMotion) {
      _animation.forward(from: 0);
    } else {
      _animation.value = 1;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_selectionChanged);
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: Tween<double>(begin: 0.35, end: 1).animate(_curve),
    child: SlideTransition(
      position: Tween<Offset>(
        begin: const Offset(0, 0.012),
        end: Offset.zero,
      ).animate(_curve),
      child: widget.child,
    ),
  );
}

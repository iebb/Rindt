import 'package:flutter/cupertino.dart';

import '../app_state.dart';

/// Account entry is a route above the existing home, so its tab controllers,
/// scroll positions and dial input survive adding or renewing an account.
class IosAccountNavigation extends StatefulWidget {
  const IosAccountNavigation({
    super.key,
    required this.state,
    required this.home,
    required this.login,
  });

  final AppState state;
  final Widget home;
  final Widget login;

  @override
  State<IosAccountNavigation> createState() => _IosAccountNavigationState();
}

class _IosAccountNavigationState extends State<IosAccountNavigation> {
  static const _homeKey = ValueKey('ios-account-home');
  static const _loginKey = ValueKey('ios-account-login');
  final _navigator = GlobalKey<NavigatorState>();

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.state,
    builder: (context, _) {
      final state = widget.state;
      final hasAccount = state.current != null;
      final reduceMotion = MediaQuery.disableAnimationsOf(context);
      return NavigatorPopHandler<void>(
        onPopWithResult: (_) => _navigator.currentState?.maybePop(),
        child: Navigator(
          key: _navigator,
          pages: [
            if (hasAccount)
              _AccountPage(
                key: _homeKey,
                reduceMotion: reduceMotion,
                canPop: false,
                child: widget.home,
              ),
            if (!hasAccount || state.addingAccount)
              _AccountPage(
                key: _loginKey,
                reduceMotion: reduceMotion,
                fullscreenDialog: true,
                canPop: hasAccount && !state.accountOperationPending,
                child: widget.login,
              ),
          ],
          onDidRemovePage: (page) {
            // State-driven completion has already cleared addingAccount. Only
            // a user pop needs to cancel the still-active account entry flow.
            if (page.key == _loginKey &&
                state.current != null &&
                state.addingAccount &&
                !state.accountOperationPending) {
              state.cancelAddAccount();
            }
          },
        ),
      );
    },
  );
}

class _AccountPage extends CupertinoPage<void> {
  const _AccountPage({
    required super.key,
    required super.child,
    required this.reduceMotion,
    super.canPop,
    super.fullscreenDialog,
  });

  final bool reduceMotion;

  @override
  Route<void> createRoute(BuildContext context) => _AccountRoute(this);
}

class _AccountRoute extends CupertinoPageRoute<void> {
  _AccountRoute(_AccountPage page)
    : super(
        settings: page,
        fullscreenDialog: page.fullscreenDialog,
        builder: (_) => page.child,
      );

  _AccountPage get _page => settings as _AccountPage;

  @override
  Duration get transitionDuration =>
      _page.reduceMotion ? Duration.zero : super.transitionDuration;

  @override
  Duration get reverseTransitionDuration =>
      _page.reduceMotion ? Duration.zero : super.reverseTransitionDuration;

  @override
  Widget buildContent(BuildContext context) => _page.child;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => _page.reduceMotion
      ? child
      : super.buildTransitions(context, animation, secondaryAnimation, child);
}

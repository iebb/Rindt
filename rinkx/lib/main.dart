import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import 'app_state.dart';
import 'app_theme.dart';
import 'ui/home_page.dart';
import 'ui/ios_account_navigation.dart';
import 'ui/login_page.dart';
import 'voice/ios_backend.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    overlayStyleFor(
      WidgetsBinding.instance.platformDispatcher.platformBrightness,
    ),
  );
  // Start account restoration even when the service starts without a UI frame.
  runApp(RindtApp(state: AppState()));
}

class RindtApp extends StatefulWidget {
  const RindtApp({super.key, this.state});

  final AppState? state;

  @override
  State<RindtApp> createState() => _RindtAppState();
}

class _RindtAppState extends State<RindtApp> {
  late final AppState state = widget.state ?? AppState();
  late final HomePage _home = HomePage(state: state);
  late final LoginPage _login = LoginPage(state: state);
  late final TextStyle _textStyle;
  String? _localeCode;
  late AppThemeMode _themeMode;

  @override
  void initState() {
    super.initState();
    _textStyle =
        (GoogleFonts.googleSansTextTheme().bodyMedium ?? const TextStyle())
            .copyWith(color: CupertinoColors.label, fontSize: 16);
    _localeCode = state.localeCode;
    _themeMode = state.themeMode;
    state.addListener(_onStateChange);
  }

  void _onStateChange() {
    if (_localeCode == state.localeCode && _themeMode == state.themeMode) {
      return;
    }
    setState(() {
      _localeCode = state.localeCode;
      _themeMode = state.themeMode;
    });
  }

  @override
  void dispose() {
    state.removeListener(_onStateChange);
    state.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoApp(
      title: 'Rindt',
      debugShowCheckedModeBanner: false,
      localizationsDelegates: const [
        L10n.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
      ],
      supportedLocales: L10n.supportedLocales,
      locale: _localeCode == null ? null : Locale(_localeCode!),
      theme: CupertinoThemeData(
        brightness: _themeMode.brightness,
        primaryColor: CupertinoColors.activeBlue,
        scaffoldBackgroundColor: CupertinoColors.systemGroupedBackground,
        barBackgroundColor: CupertinoColors.systemBackground,
        textTheme: CupertinoTextThemeData(textStyle: _textStyle),
      ),
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: overlayStyleFor(CupertinoTheme.brightnessOf(context)),
        child: supportsIosBackend
            ? ListenableBuilder(
                listenable: state,
                builder: (context, _) => Stack(
                  children: [
                    child!,
                    ActiveCallOverlay(state: state),
                    if (state.toast != null)
                      DefaultTextStyle(
                        style: CupertinoTheme.of(context).textTheme.textStyle,
                        child: IncomingToast(state: state),
                      ),
                  ],
                ),
              )
            : child!,
      ),
      home: supportsIosBackend
          ? IosAccountNavigation(state: state, home: _home, login: _login)
          : ListenableBuilder(
              listenable: state,
              builder: (context, _) =>
                  state.current == null || state.addingAccount ? _login : _home,
            ),
    );
  }
}

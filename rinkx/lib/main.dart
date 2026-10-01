import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import 'app_state.dart';
import 'ui/home_page.dart';
import 'ui/login_page.dart';

const overlayStyle = SystemUiOverlayStyle(
  statusBarColor: Color(0xFFFFFFFF),
  statusBarIconBrightness: Brightness.dark,
  statusBarBrightness: Brightness.light,
  systemNavigationBarColor: Color(0xFFFFFFFF),
  systemNavigationBarIconBrightness: Brightness.dark,
  systemNavigationBarDividerColor: Color(0x00000000),
  systemStatusBarContrastEnforced: false,
  systemNavigationBarContrastEnforced: false,
);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(overlayStyle);
  runApp(const RindtApp());
}

class RindtApp extends StatefulWidget {
  const RindtApp({super.key});

  @override
  State<RindtApp> createState() => _RindtAppState();
}

class _RindtAppState extends State<RindtApp> {
  final AppState state = AppState();
  late final HomePage _home = HomePage(state: state);
  late final LoginPage _login = LoginPage(state: state);
  late final TextStyle _textStyle;
  String? _localeCode;

  @override
  void initState() {
    super.initState();
    // Use the system font on iOS so a first launch also works offline and
    // respects the platform's text metrics without downloading a font.
    final baseStyle = defaultTargetPlatform == TargetPlatform.iOS
        ? const TextStyle()
        : GoogleFonts.googleSansTextTheme().bodyMedium ?? const TextStyle();
    _textStyle = baseStyle.copyWith(color: CupertinoColors.label, fontSize: 16);
    _localeCode = state.localeCode;
    state.addListener(_onStateChange);
  }

  void _onStateChange() {
    if (_localeCode == state.localeCode) return;
    setState(() => _localeCode = state.localeCode);
  }

  @override
  void dispose() {
    state.removeListener(_onStateChange);
    state.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: CupertinoApp(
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
        theme: const CupertinoThemeData(
          brightness: Brightness.light,
          primaryColor: CupertinoColors.activeBlue,
          scaffoldBackgroundColor: CupertinoColors.systemGroupedBackground,
          barBackgroundColor: Color(0xFFFFFFFF),
        ).copyWith(textTheme: CupertinoTextThemeData(textStyle: _textStyle)),
        home: ListenableBuilder(
          listenable: state,
          builder: (context, _) =>
              state.current == null || state.addingAccount ? _login : _home,
        ),
      ),
    );
  }
}

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

enum AppThemeMode {
  system(null),
  light(Brightness.light),
  dark(Brightness.dark);

  const AppThemeMode(this.brightness);
  final Brightness? brightness;
}

SystemUiOverlayStyle overlayStyleFor(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  return SystemUiOverlayStyle(
    statusBarColor: CupertinoColors.transparent,
    statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
    statusBarBrightness: brightness,
    systemNavigationBarColor: dark
        ? CupertinoColors.black
        : CupertinoColors.white,
    systemNavigationBarIconBrightness: dark
        ? Brightness.light
        : Brightness.dark,
    systemNavigationBarDividerColor: CupertinoColors.transparent,
    systemStatusBarContrastEnforced: false,
    systemNavigationBarContrastEnforced: false,
  );
}

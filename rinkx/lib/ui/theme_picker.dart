import 'package:flutter/cupertino.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import '../app_state.dart';
import '../app_theme.dart';

String themeModeLabel(L10n l10n, AppThemeMode mode) => switch (mode) {
  AppThemeMode.dark => l10n.darkMode,
  AppThemeMode.light => l10n.lightMode,
  AppThemeMode.system => l10n.followSystem,
};

Future<void> showThemePicker(BuildContext context, AppState state) async {
  final l10n = L10n.of(context);
  final mode = await showCupertinoModalPopup<AppThemeMode>(
    context: context,
    builder: (context) => CupertinoActionSheet(
      title: Text(l10n.appearance),
      actions: [
        for (final mode in [
          AppThemeMode.dark,
          AppThemeMode.light,
          AppThemeMode.system,
        ])
          CupertinoActionSheetAction(
            isDefaultAction: state.themeMode == mode,
            onPressed: () => Navigator.pop(context, mode),
            child: Text(themeModeLabel(l10n, mode)),
          ),
      ],
      cancelButton: CupertinoActionSheetAction(
        onPressed: () => Navigator.pop(context),
        child: Text(l10n.cancel),
      ),
    ),
  );
  if (mode != null) await state.setThemeMode(mode);
}

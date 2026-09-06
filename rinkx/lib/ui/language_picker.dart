import 'package:flutter/cupertino.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import '../app_state.dart';

String _selectedCode(BuildContext context, AppState state) =>
    state.localeCode ?? Localizations.localeOf(context).languageCode;

String selectedLanguageLabel(BuildContext context, AppState state) =>
    _selectedCode(context, state) == 'zh' ? '中文' : 'EN';

String selectedLanguageName(BuildContext context, AppState state) {
  final l10n = L10n.of(context);
  return _selectedCode(context, state) == 'zh'
      ? l10n.simplifiedChinese
      : l10n.english;
}

Future<void> showLanguagePicker(BuildContext context, AppState state) async {
  final l10n = L10n.of(context);
  final selected = _selectedCode(context, state);
  final code = await showCupertinoModalPopup<String>(
    context: context,
    builder: (context) => CupertinoActionSheet(
      title: Text(l10n.language),
      actions: [
        CupertinoActionSheetAction(
          isDefaultAction: selected == 'en',
          onPressed: () => Navigator.pop(context, 'en'),
          child: Text(l10n.english),
        ),
        CupertinoActionSheetAction(
          isDefaultAction: selected == 'zh',
          onPressed: () => Navigator.pop(context, 'zh'),
          child: Text(l10n.simplifiedChinese),
        ),
      ],
      cancelButton: CupertinoActionSheetAction(
        onPressed: () => Navigator.pop(context),
        child: Text(l10n.cancel),
      ),
    ),
  );
  if (code != null) await state.setLocale(code);
}

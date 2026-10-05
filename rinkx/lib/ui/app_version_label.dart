import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

class AppVersionLabel extends StatefulWidget {
  const AppVersionLabel({super.key});

  @override
  State<AppVersionLabel> createState() => _AppVersionLabelState();
}

class _AppVersionLabelState extends State<AppVersionLabel> {
  static const _channel = MethodChannel('rinkx/voice');
  late final Future<String?> _label = _loadVersion();

  Future<String?> _loadVersion() async {
    try {
      final info = await _channel.invokeMapMethod<String, dynamic>(
        'appVersion',
      );
      final version = '${info?['version'] ?? ''}'.trim();
      final build = '${info?['build'] ?? ''}'.trim();
      if (version.isEmpty) return null;
      return build.isEmpty ? 'Rindt $version' : 'Rindt $version ($build)';
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<String?>(
    future: _label,
    builder: (context, snapshot) {
      final label = snapshot.data;
      if (label == null) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            color: CupertinoColors.secondaryLabel.resolveFrom(context),
          ),
        ),
      );
    },
  );
}

import 'package:flutter/cupertino.dart';
import 'package:rinkx/l10n/app_localizations.dart';
import 'package:webview_flutter/webview_flutter.dart';

Future<String?> solveSlider(BuildContext context) {
  return showCupertinoModalPopup<String?>(
    context: context,
    builder: (ctx) => const _SliderCaptchaSheet(),
  );
}

class _SliderCaptchaSheet extends StatefulWidget {
  const _SliderCaptchaSheet();

  @override
  State<_SliderCaptchaSheet> createState() => _SliderCaptchaSheetState();
}

class _SliderCaptchaSheetState extends State<_SliderCaptchaSheet> {
  late final WebViewController controller;
  bool done = false;
  bool webFailed = false;
  bool loaded = false;

  @override
  void initState() {
    super.initState();
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..enableZoom(false)
      ..setBackgroundColor(CupertinoColors.transparent)
      ..addJavaScriptChannel(
        'CaptchaBridge',
        onMessageReceived: (msg) {
          final token = msg.message.trim();
          if (token.isEmpty || done || !mounted) return;
          done = true;
          Navigator.of(context).pop(token);
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) {
            _injectBridge();
            if (mounted) _updateTheme();
            if (mounted) setState(() => loaded = true);
          },
          onWebResourceError: (_) {
            if (mounted) setState(() => webFailed = true);
          },
        ),
      )
      ..loadFlutterAsset('assets/captcha/slider.html');
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (loaded) _updateTheme();
  }

  void _updateTheme() {
    final dark = CupertinoTheme.brightnessOf(context) == Brightness.dark;
    controller.runJavaScript(
      "document.documentElement.dataset.theme = '${dark ? 'dark' : 'light'}';",
    );
  }

  void _injectBridge() {
    controller.runJavaScript('''
      window.Jegotrip = {
        captchaVerifyCallback: function(p) {
          var t = typeof p === 'string' ? p : JSON.stringify(p);
          if (window.CaptchaBridge) CaptchaBridge.postMessage(t);
        }
      };
    ''');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Container(
      height: MediaQuery.of(context).size.height * 0.48,
      decoration: BoxDecoration(
        color: CupertinoColors.systemBackground.resolveFrom(context),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 5,
              decoration: BoxDecoration(
                color: CupertinoColors.systemGrey4.resolveFrom(context),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.slideToVerify,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  CupertinoButton(
                    padding: const EdgeInsets.all(8),
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Icon(CupertinoIcons.xmark_circle_fill),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Stack(
                children: [
                  if (loaded && !webFailed)
                    WebViewWidget(controller: controller),
                  if (!loaded || webFailed)
                    Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (webFailed)
                            const Icon(CupertinoIcons.exclamationmark_circle)
                          else
                            const CupertinoActivityIndicator(),
                          const SizedBox(height: 10),
                          Text(
                            webFailed
                                ? l10n.captchaFailed
                                : l10n.loadingCaptcha,
                          ),
                          if (webFailed)
                            CupertinoButton(
                              onPressed: () =>
                                  Navigator.of(context).pop('skip'),
                              child: Text(l10n.skip),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

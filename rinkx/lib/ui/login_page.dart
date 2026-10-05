import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:rinkx/l10n/app_localizations.dart';

import '../app_state.dart';
import '../voice/ios_backend.dart';
import 'jochen_settings_page.dart';
import 'language_picker.dart';
import 'slider_captcha.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({super.key, required this.state});
  final AppState state;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  static const china = '86';
  final mobile = TextEditingController();
  final secret = TextEditingController();
  var mode = _Mode.sms;
  var cooldown = 0;
  Timer? timer;

  String get _phone {
    var n = mobile.text.trim().replaceAll(RegExp(r'[\s-]'), '');
    if (n.startsWith('+86')) n = n.substring(3);
    if (n.startsWith('0086')) n = n.substring(4);
    if (n.startsWith('86') && n.length > 11) n = n.substring(2);
    return n;
  }

  bool get _phoneOk => RegExp(r'^1\d{10}$').hasMatch(_phone);

  @override
  void initState() {
    super.initState();
    _applyLoginMobile();
    mobile.addListener(() => setState(() {}));
    secret.addListener(() => setState(() {}));
    widget.state.addListener(_onStateChange);
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChange);
    timer?.cancel();
    mobile.dispose();
    secret.dispose();
    super.dispose();
  }

  void _onStateChange() {
    if (!mounted) return;
    _applyLoginMobile();
    setState(() {});
  }

  void _applyLoginMobile() {
    final preset = widget.state.loginMobile;
    if (preset == null || preset.isEmpty || mobile.text == preset) return;
    mobile.value = TextEditingValue(
      text: preset,
      selection: TextSelection.collapsed(offset: preset.length),
    );
  }

  void _tick(int seconds) {
    timer?.cancel();
    setState(() => cooldown = seconds);
    timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (cooldown <= 1) {
        t.cancel();
        setState(() => cooldown = 0);
      } else {
        setState(() => cooldown--);
      }
    });
  }

  Future<void> _sendSms(L10n l10n) async {
    if (!_phoneOk) {
      widget.state.flash(l10n.enterMobile);
      return;
    }
    secret.clear();
    FocusManager.instance.primaryFocus?.unfocus();
    widget.state.flash(l10n.openingCaptcha);
    final token = await solveSlider(context);
    if (!mounted) return;
    if (token == null || token.isEmpty) {
      widget.state.flash(l10n.captchaCancelled);
      return;
    }
    widget.state.flash(l10n.sendingCode);
    if (token == 'skip') {
      await widget.state.sendCode(china, _phone);
    } else {
      await widget.state.sendCodeWithCaptcha(
        country: china,
        mobile: _phone,
        captchaVerifyParam: token,
      );
    }
    if (!mounted) return;
    if (widget.state.notice == 'Code sent') {
      widget.state.flash(l10n.codeSent);
      _tick(60);
    }
  }

  Future<void> _signIn(L10n l10n) async {
    if (widget.state.accountActionsBlocked) return;
    if (!_phoneOk) {
      widget.state.flash(l10n.enterMobile);
      return;
    }
    final value = secret.text.trim();
    if (value.isEmpty) {
      widget.state.flash(
        mode == _Mode.sms ? l10n.enterSmsCode : l10n.enterPassword,
      );
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    if (mode == _Mode.sms) {
      await widget.state.loginCode(china, _phone, value);
    } else {
      await widget.state.loginPassword(china, _phone, value);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final l10n = L10n.of(context);
    final canSend = _phoneOk && cooldown == 0 && !s.busy;
    final canSubmit = _phoneOk && secret.text.trim().isNotEmpty && !s.busy;
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        backgroundColor: CupertinoColors.systemBackground.resolveFrom(context),
        automaticBackgroundVisibility: false,
        transitionBetweenRoutes: false,
        leading: s.addingAccount
            ? CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: s.accountOperationPending
                    ? null
                    : s.cancelAddAccount,
                child: const Icon(CupertinoIcons.back),
              )
            : null,
        middle: Text(
          s.loginMobile != null
              ? l10n.relogin
              : s.addingAccount
              ? l10n.addAccount
              : l10n.signIn,
        ),
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: () => showLanguagePicker(context, s),
          child: Text(selectedLanguageLabel(context, s)),
        ),
      ),
      child: GestureDetector(
        onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 28, 20, 24),
            children: [
              if (!s.addingAccount && s.loginMobile == null) ...[
                Text(
                  l10n.welcome,
                  style: TextStyle(
                    color: CupertinoColors.secondaryLabel.resolveFrom(context),
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 20),
              ],
              if (supportsIosBackend && s.loginMobile == null) ...[
                CupertinoButton.filled(
                  onPressed: s.busy
                      ? null
                      : () => Navigator.of(context).push(
                          CupertinoPageRoute<void>(
                            builder: (_) => JochenSettingsPage(
                              state: s,
                              signIn: !s.usesIosBackend,
                            ),
                          ),
                        ),
                  child: Text(
                    s.usesIosBackend ? l10n.jochenServer : l10n.jochenLogin,
                  ),
                ),
                const SizedBox(height: 24),
                Text(
                  l10n.jochenPhoneLogin,
                  style: TextStyle(
                    color: CupertinoColors.secondaryLabel.resolveFrom(context),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (s.loginMobile != null) ...[
                Text(
                  l10n.reloginSubtitle,
                  style: TextStyle(
                    color: CupertinoColors.secondaryLabel.resolveFrom(context),
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 28),
              ],
              CupertinoFormSection.insetGrouped(
                margin: EdgeInsets.zero,
                children: [
                  CupertinoFormRow(
                    prefix: SizedBox(width: 72, child: Text(l10n.mobile)),
                    child: CupertinoTextField.borderless(
                      controller: mobile,
                      placeholder: '138 0000 0000',
                      keyboardType: TextInputType.phone,
                      textInputAction: TextInputAction.next,
                      prefix: const Padding(
                        padding: EdgeInsets.only(right: 8),
                        child: Text('+86'),
                      ),
                    ),
                  ),
                  CupertinoFormRow(
                    prefix: SizedBox(
                      width: 72,
                      child: Text(
                        mode == _Mode.sms ? l10n.smsCode : l10n.password,
                      ),
                    ),
                    child: CupertinoTextField.borderless(
                      controller: secret,
                      placeholder: mode == _Mode.sms ? '000000' : l10n.password,
                      obscureText: mode == _Mode.password,
                      textInputAction: TextInputAction.go,
                      keyboardType: mode == _Mode.sms
                          ? TextInputType.number
                          : TextInputType.visiblePassword,
                      onSubmitted: (_) => _signIn(l10n),
                      suffix: mode == _Mode.sms
                          ? CupertinoButton(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              onPressed: canSend ? () => _sendSms(l10n) : null,
                              child: s.busy && cooldown == 0
                                  ? const CupertinoActivityIndicator()
                                  : Text(
                                      cooldown > 0
                                          ? l10n.resendIn(cooldown)
                                          : l10n.sendCode,
                                      style: const TextStyle(fontSize: 14),
                                    ),
                            )
                          : null,
                    ),
                  ),
                ],
              ),
              CupertinoButton(
                onPressed: () {
                  secret.clear();
                  setState(() {
                    mode = mode == _Mode.sms ? _Mode.password : _Mode.sms;
                  });
                },
                child: Text(
                  mode == _Mode.sms
                      ? l10n.signInWithPassword
                      : l10n.signInWithSms,
                ),
              ),
              if (s.notice != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    s.notice!,
                    style: TextStyle(
                      color: CupertinoColors.secondaryLabel.resolveFrom(
                        context,
                      ),
                    ),
                  ),
                ),
              const SizedBox(height: 24),
              CupertinoButton.filled(
                onPressed: canSubmit ? () => _signIn(l10n) : null,
                child: s.busy
                    ? const CupertinoActivityIndicator(
                        color: CupertinoColors.white,
                      )
                    : Text(l10n.continueAction),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _Mode { sms, password }

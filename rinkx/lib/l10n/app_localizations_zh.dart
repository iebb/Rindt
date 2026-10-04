// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Chinese (`zh`).
class L10nZh extends L10n {
  L10nZh([String locale = 'zh']) : super(locale);

  @override
  String get appName => 'Rindt';

  @override
  String get signIn => '登录';

  @override
  String get addAccount => '添加账号';

  @override
  String get signInSubtitle => '使用中国大陆手机号登录。';

  @override
  String get reloginSubtitle => '请重新登录以续期此账号。';

  @override
  String get mobile => '手机号';

  @override
  String get smsCode => '短信验证码';

  @override
  String get password => '密码';

  @override
  String get sendCode => '发送验证码';

  @override
  String resendIn(int seconds) {
    return '$seconds 秒后可重发';
  }

  @override
  String get continueAction => '继续';

  @override
  String get signInWithPassword => '使用密码登录';

  @override
  String get signInWithSms => '使用短信登录';

  @override
  String get enterMobile => '请输入 11 位手机号';

  @override
  String get enterSmsCode => '请输入短信验证码';

  @override
  String get enterPassword => '请输入密码';

  @override
  String get openingCaptcha => '正在打开验证…';

  @override
  String get captchaCancelled => '已取消验证';

  @override
  String get sendingCode => '正在发送验证码…';

  @override
  String get codeSent => '验证码已发送';

  @override
  String get slideToVerify => '滑动完成验证';

  @override
  String get captchaFailed => '验证加载失败。';

  @override
  String get skip => '跳过';

  @override
  String get loadingCaptcha => '正在加载验证…';

  @override
  String get messages => '短信';

  @override
  String get voice => '通话';

  @override
  String get accounts => '账号';

  @override
  String get noMessages => '暂无短信';

  @override
  String get noMessagesHint => '号码托管后，历史短信和新短信会显示在这里。';

  @override
  String get syncLive => '已连接';

  @override
  String get syncConnecting => '连接中…';

  @override
  String get syncOffline => '未连接';

  @override
  String get numberParking => '号码托管';

  @override
  String get numberParkingZh => '号码托管';

  @override
  String get parkingOn => '该号码的来电和短信正在托管到本机。';

  @override
  String get parkingOff => '该号码尚未托管。';

  @override
  String get deviceVerified => '设备已验证';

  @override
  String get deviceUnverified => '需要验证设备';

  @override
  String get verifyDevice => '验证设备';

  @override
  String get phonePermission => '电话权限';

  @override
  String get phonePermissionBody => '完成安全验证需要电话权限，以确认托管号码正在本机使用。目前支持中国移动号码。';

  @override
  String get notNow => '暂不';

  @override
  String get authorize => '去授权';

  @override
  String get trustedHint => '本机可以控制号码托管。';

  @override
  String get untrustedHint => '授权电话权限，确认托管的中国移动号码正在本机使用。';

  @override
  String get enableRoamingTitle => '请开启数据漫游';

  @override
  String get enableRoamingBody =>
      '请先为此 SIM 卡开启数据漫游，然后继续。Rindt 会通过移动网络验证该号码正在本机使用，验证成功后再开启号码托管。';

  @override
  String get enableRoamingManuallyTitle => '请手动开启数据漫游';

  @override
  String get enableRoamingManuallyBody =>
      '请在 iPhone 上打开“设置”>“蜂窝网络”，选择此 SIM 卡并开启“数据漫游”。完成后返回 Rindt。iOS 不允许 Rindt 代为更改此设置。';

  @override
  String get dataRoamingEnabled => '我已开启';

  @override
  String get operationFailed => '操作失败';

  @override
  String get operationFailedBody => '请求未能完成，请检查网络后重试。';

  @override
  String get ok => '好';

  @override
  String get justalkRouter => 'Justalk 路由';

  @override
  String get connectRouter => '连接';

  @override
  String get voiceConnecting => '正在连接通话…';

  @override
  String get retry => '重试';

  @override
  String get enterNumber => '输入号码';

  @override
  String get callDialing => '正在拨号…';

  @override
  String get callRinging => '正在响铃…';

  @override
  String get callConnecting => '正在连接…';

  @override
  String get callConnected => '通话中';

  @override
  String get callEnded => '通话已结束';

  @override
  String get callIncoming => '来电';

  @override
  String get answerCall => '接听';

  @override
  String get declineCall => '拒接';

  @override
  String get mute => '静音';

  @override
  String get record => '录音';

  @override
  String get recording => '录音中';

  @override
  String get speaker => '免提';

  @override
  String get earpiece => '听筒';

  @override
  String get audioOutput => '通话音频';

  @override
  String get keypad => '拨号键盘';

  @override
  String get hangUp => '挂断';

  @override
  String get callHistory => '通话记录';

  @override
  String get incomingCallType => '拨入';

  @override
  String get outgoingCallType => '拨出';

  @override
  String get callDuration => '时长';

  @override
  String get callNotConnected => '未接通';

  @override
  String get missedCallType => '未接来电';

  @override
  String get durationNotRecorded => '未记录';

  @override
  String get callHistoryHint => '点按记录可填入拨号栏';

  @override
  String get recentCalls => '最近通话';

  @override
  String get noRecentCalls => '暂无记录';

  @override
  String get deleteDigit => '删除一位';

  @override
  String get language => '语言';

  @override
  String get preferences => '偏好设置';

  @override
  String get appearance => '外观';

  @override
  String get darkMode => '暗色模式';

  @override
  String get lightMode => '浅色模式';

  @override
  String get followSystem => '跟随系统';

  @override
  String get english => 'English';

  @override
  String get simplifiedChinese => '简体中文';

  @override
  String get active => '当前';

  @override
  String get relogin => '重新登录';

  @override
  String get loginExpired => '登录已失效';

  @override
  String get routerOnline => '路由已连接';

  @override
  String get routerConnecting => '路由连接中…';

  @override
  String get routerOffline => '路由未连接';

  @override
  String get routerFailed => '路由连接失败';

  @override
  String get useAccount => '切换';

  @override
  String get exportJson => '导出';

  @override
  String get importJson => '导入';

  @override
  String get removeCurrent => '移除当前账号';

  @override
  String get switchAccount => '切换账号';

  @override
  String get cancel => '取消';

  @override
  String get today => '今天';

  @override
  String get yesterday => '昨天';
}

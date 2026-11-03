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
  String get welcome => '欢迎使用 Rindt';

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
  String get allInboxes => '所有收件箱';

  @override
  String get voice => '通话';

  @override
  String get accounts => '账号';

  @override
  String get searchMessages => '搜索短信';

  @override
  String get noSearchResults => '无搜索结果';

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
      '请在 iPhone 上打开“设置”>“蜂窝网络”，选择此 SIM 卡并开启“数据漫游”。完成后返回 Rindt。';

  @override
  String get dataRoamingEnabled => '我已开启';

  @override
  String get operationFailed => '操作失败';

  @override
  String get operationFailedBody => '请求未能完成，请检查网络后重试。';

  @override
  String get ok => '好';

  @override
  String get justalkRouter => '语音与短信';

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
  String get backToCall => '返回通话';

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
  String get routerOnline => '语音已连接';

  @override
  String get connectionConnected => '已连接';

  @override
  String get connectionDisconnected => '未连接';

  @override
  String get routerConnecting => '语音未连接，正在连接…';

  @override
  String get routerOffline => '语音未连接';

  @override
  String get callAvailable => '可通话';

  @override
  String get callUnavailable => '暂不可通话';

  @override
  String get routerFailed => '语音连接失败';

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

  @override
  String get jochenServer => 'Jochen 服务器';

  @override
  String get jochenDescription => '可选：让 Rindt 在后台也能收到来电和短信通知。未添加时继续使用手机直连。';

  @override
  String get jochenUrl => '服务器地址';

  @override
  String get jochenToken => '设备令牌';

  @override
  String get jochenTokenHint => '从 Jochen 网页复制';

  @override
  String get jochenSave => '保存';

  @override
  String get jochenRemove => '退出 Jochen';

  @override
  String get jochenDirect => '手机直连';

  @override
  String get jochenConnected => 'Jochen 已连接';

  @override
  String get jochenConfigured => '未连接';

  @override
  String get jochenPushPermission => '开启通知权限';

  @override
  String get jochenApnsReady => '已取得通知令牌';

  @override
  String get jochenApnsPending => '尚未取得通知令牌';

  @override
  String get jochenVoipReady => '已取得来电推送令牌';

  @override
  String get jochenVoipPending => '尚未取得来电推送令牌';

  @override
  String get jochenCallkit => '系统来电（CallKit）';

  @override
  String get jochenCallkitHelp => '部分地区无法使用 CallKit，仍可使用应用内通话界面。';

  @override
  String get jochenAccounts => '服务器账户';

  @override
  String get jochenAccountsHelp => '已登录号码会与 Jochen 关联。请先在服务器导入相同账号。';

  @override
  String get jochenNoAccounts => '服务器暂无账户';

  @override
  String get jochenInvalidUrl => '请输入有效的 HTTPS 服务器地址';

  @override
  String get jochenMissingToken => '请输入接入令牌';

  @override
  String get jochenInCall => '通话结束后再操作';

  @override
  String get jochenRefresh => '刷新连接状态';

  @override
  String get jochenSimulatorNote =>
      '推送令牌需要 Apple 签名及受支持的设备。TestFlight 使用生产推送环境。';

  @override
  String get jochenNotificationsDenied => '请在 iOS 系统设置中为 Rindt 开启通知权限。';

  @override
  String get jochenLogin => '使用 Jochen 登录';

  @override
  String get jochenPhoneLogin => '手机号登录';

  @override
  String get jochenUpload => '同步到 Jochen';

  @override
  String get jochenUploadAndConnect => '上传账户并连接';

  @override
  String get jochenUseServerAccounts => '使用服务器账户';

  @override
  String get jochenPendingAccounts => '待同步账户';

  @override
  String get jochenSynced => '已同步';

  @override
  String get jochenNothingToUpload => '没有待同步账户';

  @override
  String get jochenVerifyAccount => '请重新验证待同步的号码';

  @override
  String get jochenInvalidToken => '接入令牌不正确';

  @override
  String get jochenUpdateServer => '请先更新 Jochen 服务端';

  @override
  String get jochenInvalidResponse => '服务器响应无效';

  @override
  String get jochenTlsError => '服务器证书无效';

  @override
  String get jochenConnectionFailed => 'Jochen 连接失败';

  @override
  String get jochenDisconnected => 'Jochen 未连接';

  @override
  String get jochenConnecting => 'Jochen 正在连接';

  @override
  String get jochenConnection => '服务器连接';

  @override
  String get jochenNotifications => '通知';

  @override
  String get jochenBackgroundCalls => '后台来电';

  @override
  String get jochenEnabled => '已开启';

  @override
  String get jochenDisabled => '未开启';

  @override
  String get jochenUnavailable => '暂不可用';

  @override
  String get jochenOpenSettings => '去设置';

  @override
  String get jochenSyncServerAccounts => '同步服务器账户';

  @override
  String get jochenNotificationPermission => '通知权限';

  @override
  String get jochenPushService => '推送服务';

  @override
  String get jochenSaved => '已保存';

  @override
  String get accountOperationInProgress => '请等待当前操作完成';

  @override
  String get routerReconnecting => '语音未连接，正在重新连接…';

  @override
  String get jochenSyncPending => '等待同步';

  @override
  String get callMediaLocal => '本机语音';

  @override
  String get callMediaConnectingLocal => '正在连接本机语音';

  @override
  String get callMediaRelay => '服务器转接';

  @override
  String get callMediaConnectingRelay => '正在连接服务器语音';

  @override
  String get connectionRetryingAutomatically => '正在自动重试';

  @override
  String get localTakeover => '本地接管';

  @override
  String get restoreServerReception => '恢复服务器接听';

  @override
  String get localReception => '本机接听已启用';

  @override
  String get serverReceptionPaused => '服务器接听已暂停';

  @override
  String get retryConnection => '重试连接';

  @override
  String get localDialOnDemand => '外呼将在拨号时连接';

  @override
  String get waitingForServerReception => '等待恢复服务器接听';

  @override
  String get serverReceptionReady => '服务器接听已就绪';

  @override
  String get restoringServerReception => '正在恢复服务器接听';

  @override
  String get serverReceptionRestoreFailed => '恢复未完成，请重试';

  @override
  String get restoreServerReceptionHint => '恢复后由 Jochen 转接来电';

  @override
  String get restoreServerReceptionWhenConnected => '连接后会自动恢复服务器接听';

  @override
  String get receptionOnOtherDevice => '其他手机正在接听';

  @override
  String get retryServerReception => '重试恢复';

  @override
  String get callSettings => '通话设置';

  @override
  String get defaultOutgoingNumber => '默认外呼号码';

  @override
  String get outgoingNumber => '本次外呼号码';

  @override
  String get receiveOnThisPhone => '本机接听';

  @override
  String get incomingDisabled => '本机接听已关闭';

  @override
  String get incomingViaTelegram => '来电由 Telegram 接听';

  @override
  String get incomingNotForwarded => '来电不转接';

  @override
  String get incomingPreferenceFailed => '保存失败，请检查连接后重试';

  @override
  String get outgoingPreparing => '正在准备外呼';

  @override
  String get recordings => '录音';

  @override
  String get callRecording => '通话录音';

  @override
  String get noRecordings => '暂无录音';

  @override
  String get playRecording => '播放';

  @override
  String get exportRecording => '导出';

  @override
  String get viewRecordings => '查看录音';

  @override
  String get recordingIncomplete => '录音未完成';

  @override
  String get recordingWaitForCall => '通话结束后可播放或导出';

  @override
  String get recordingFileMissing => '录音文件不存在';

  @override
  String get recordingOpenFailed => '无法打开录音，请重试';

  @override
  String get callDiagnostics => '通话诊断';

  @override
  String get callDiagnosticsHint => '开启后复现一次，再关闭并导出';

  @override
  String get exportCallDiagnostics => '导出诊断';

  @override
  String get callDiagnosticsLoadFailed => '无法读取诊断状态，请重试';

  @override
  String get callDiagnosticsChangeFailed => '诊断设置未保存，请重试';

  @override
  String get callDiagnosticsExportFailed => '无法导出诊断，请重试';

  @override
  String get smsSelect => '选择';

  @override
  String get smsSelectAll => '全选';

  @override
  String get smsDeselectAll => '取消全选';

  @override
  String get smsDelete => '删除';

  @override
  String get smsCopy => '复制';

  @override
  String smsSelectedCount(int count) {
    return '已选 $count 条';
  }

  @override
  String smsDeleteCount(int count) {
    return '删除 $count 条短信？';
  }

  @override
  String get smsDeleteLocalOnly => '这些短信将从本机删除。';

  @override
  String get smsDeleteFailed => '删除失败，请重试。';

  @override
  String get dialAreaCodeReminder => '记得加当地区号哦！';

  @override
  String get prepareOutgoingCall => '接管通话';

  @override
  String get preparingOutgoingCall => '正在接管通话…';

  @override
  String outgoingReadyCountdown(String time) {
    return '可直接拨号，$time 后恢复服务器';
  }

  @override
  String get jochenDeviceKey => '设备令牌';

  @override
  String get jochenDeviceKeyHelp => '在 App 获取独立令牌，再到服务器的 iOS 接入页关联号码。';

  @override
  String get jochenGetDeviceKey => '获取设备令牌';

  @override
  String get jochenCopyDeviceKey => '复制设备令牌';

  @override
  String get jochenDeviceKeyCopied => '设备令牌已复制';

  @override
  String get jochenPairingPending => '请复制设备令牌，到服务器的 iOS 接入页关联号码后再连接。';

  @override
  String get jochenRegistrationLimit => '设备注册次数过多，请稍后重试或联系管理员。';
}

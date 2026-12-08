// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class L10nEn extends L10n {
  L10nEn([String locale = 'en']) : super(locale);

  @override
  String get appName => 'Rindt';

  @override
  String get signIn => 'Sign in';

  @override
  String get addAccount => 'Add account';

  @override
  String get welcome => 'Welcome to Rindt';

  @override
  String get reloginSubtitle =>
      'Sign in again to renew this account\'s session.';

  @override
  String get mobile => 'Mobile';

  @override
  String get smsCode => 'SMS code';

  @override
  String get password => 'Password';

  @override
  String get sendCode => 'Send code';

  @override
  String resendIn(int seconds) {
    return 'Resend in ${seconds}s';
  }

  @override
  String get continueAction => 'Continue';

  @override
  String get signInWithPassword => 'Use password';

  @override
  String get signInWithSms => 'Use SMS code';

  @override
  String get enterMobile => 'Enter an 11-digit mobile number';

  @override
  String get enterSmsCode => 'Enter the SMS code';

  @override
  String get enterPassword => 'Enter password';

  @override
  String get openingCaptcha => 'Opening captcha…';

  @override
  String get captchaCancelled => 'Captcha cancelled';

  @override
  String get sendingCode => 'Sending code…';

  @override
  String get codeSent => 'Code sent';

  @override
  String get slideToVerify => 'Slide to verify';

  @override
  String get captchaFailed => 'Captcha failed to load.';

  @override
  String get skip => 'Skip';

  @override
  String get loadingCaptcha => 'Loading captcha…';

  @override
  String get messages => 'Messages';

  @override
  String get allInboxes => 'All inboxes';

  @override
  String get voice => 'Voice';

  @override
  String get accounts => 'Accounts';

  @override
  String get searchMessages => 'Search messages';

  @override
  String get noSearchResults => 'No results';

  @override
  String get noMessages => 'No messages yet';

  @override
  String get noMessagesHint =>
      'History and new SMS appear here after the number is parked.';

  @override
  String get syncLive => 'Live';

  @override
  String get syncConnecting => 'Connecting…';

  @override
  String get syncOffline => 'Offline';

  @override
  String get numberParking => 'Number parking';

  @override
  String get numberParkingZh => '号码托管';

  @override
  String get parkingOn =>
      'Incoming calls and SMS for this number are parked on this device.';

  @override
  String get parkingOff => 'Parking is off for this number.';

  @override
  String get deviceVerified => 'Device verified';

  @override
  String get deviceUnverified => 'Verification required';

  @override
  String get verifyDevice => 'Verify device';

  @override
  String get phonePermission => 'Phone permission';

  @override
  String get phonePermissionBody =>
      'To complete security verification, Rindt needs phone permission to confirm that the managed number is active on this device. This currently supports mainland China Mobile numbers.';

  @override
  String get notNow => 'Not now';

  @override
  String get authorize => 'Authorize';

  @override
  String get trustedHint => 'This device can control parking.';

  @override
  String get untrustedHint =>
      'Authorize phone access to confirm that the managed China Mobile number is active on this device.';

  @override
  String get enableRoamingTitle => 'Turn on data roaming';

  @override
  String get enableRoamingBody =>
      'Turn on data roaming for this SIM, then continue. Rindt uses the mobile network to verify that this number is active on this device before enabling parking.';

  @override
  String get enableRoamingManuallyTitle => 'Turn on data roaming manually';

  @override
  String get enableRoamingManuallyBody =>
      'On iPhone, open Settings > Cellular, select this SIM, and turn on Data Roaming. Return to Rindt when finished.';

  @override
  String get dataRoamingEnabled => 'I\'ve turned it on';

  @override
  String get operationFailed => 'Operation failed';

  @override
  String get operationFailedBody =>
      'The request could not be completed. Check your connection and try again.';

  @override
  String get ok => 'OK';

  @override
  String get justalkRouter => 'Voice and messages';

  @override
  String get connectRouter => 'Connect';

  @override
  String get voiceConnecting => 'Connecting voice…';

  @override
  String get retry => 'Retry';

  @override
  String get enterNumber => 'Enter a number';

  @override
  String get callDialing => 'Dialing…';

  @override
  String get callRinging => 'Ringing…';

  @override
  String get callConnecting => 'Connecting…';

  @override
  String get callConnected => 'Connected';

  @override
  String get callEnded => 'Call ended';

  @override
  String get callIncoming => 'Incoming call';

  @override
  String get answerCall => 'Answer';

  @override
  String get declineCall => 'Decline';

  @override
  String get mute => 'Mute';

  @override
  String get record => 'Record';

  @override
  String get recording => 'Recording';

  @override
  String get speaker => 'Speaker';

  @override
  String get earpiece => 'Earpiece';

  @override
  String get audioOutput => 'Audio output';

  @override
  String get keypad => 'Keypad';

  @override
  String get backToCall => 'Back to call';

  @override
  String get hangUp => 'End call';

  @override
  String get callHistory => 'Call history';

  @override
  String get incomingCallType => 'Incoming';

  @override
  String get outgoingCallType => 'Outgoing';

  @override
  String get callDuration => 'Duration';

  @override
  String get callNotConnected => 'Not connected';

  @override
  String get missedCallType => 'Missed call';

  @override
  String get durationNotRecorded => 'Not recorded';

  @override
  String get callHistoryHint => 'Tap a record to fill the dial pad';

  @override
  String get recentCalls => 'Recent';

  @override
  String get noRecentCalls => 'No recent calls';

  @override
  String get deleteDigit => 'Delete digit';

  @override
  String get language => 'Language';

  @override
  String get preferences => 'Preferences';

  @override
  String get appearance => 'Appearance';

  @override
  String get darkMode => 'Dark mode';

  @override
  String get lightMode => 'Light mode';

  @override
  String get followSystem => 'Follow system';

  @override
  String get english => 'English';

  @override
  String get simplifiedChinese => 'Simplified Chinese';

  @override
  String get active => 'Active';

  @override
  String get relogin => 'Sign in again';

  @override
  String get loginExpired => 'Login expired';

  @override
  String get routerOnline => 'Voice connected';

  @override
  String get connectionConnected => 'Connected';

  @override
  String get connectionDisconnected => 'Disconnected';

  @override
  String get routerConnecting => 'Voice disconnected, connecting…';

  @override
  String get routerOffline => 'Voice disconnected';

  @override
  String get callAvailable => 'Calls available';

  @override
  String get callUnavailable => 'Calls unavailable';

  @override
  String get routerFailed => 'Voice connection failed';

  @override
  String get useAccount => 'Use';

  @override
  String get exportJson => 'Export';

  @override
  String get importJson => 'Import';

  @override
  String get removeCurrent => 'Remove current';

  @override
  String get switchAccount => 'Switch account';

  @override
  String get cancel => 'Cancel';

  @override
  String get today => 'Today';

  @override
  String get yesterday => 'Yesterday';

  @override
  String get jochenServer => 'Jochen server';

  @override
  String get jochenDescription =>
      'Optional: receive incoming calls and SMS while Rindt is in the background. Without Jochen, Rindt connects directly while running.';

  @override
  String get jochenUrl => 'Server address';

  @override
  String get jochenToken => 'Device key';

  @override
  String get jochenTokenHint => 'Copy from the Jochen web page';

  @override
  String get jochenSave => 'Save';

  @override
  String get jochenRemove => 'Sign out of Jochen';

  @override
  String get jochenDirect => 'Direct connection';

  @override
  String get jochenConnected => 'Jochen connected';

  @override
  String get jochenConfigured => 'Disconnected';

  @override
  String get jochenPushPermission => 'Enable notifications';

  @override
  String get jochenApnsReady => 'Notification token registered';

  @override
  String get jochenApnsPending => 'Notification token not available yet';

  @override
  String get jochenVoipReady => 'Incoming call token registered';

  @override
  String get jochenVoipPending => 'Incoming call token not available yet';

  @override
  String get jochenCallkit => 'System calls (CallKit)';

  @override
  String get jochenCallkitHelp =>
      'CallKit may be unavailable in some regions. Calls can still use the in-app interface.';

  @override
  String get jochenAccounts => 'Server accounts';

  @override
  String get jochenAccountsHelp =>
      'Your signed-in numbers are registered with Jochen. Import the same accounts on the server first.';

  @override
  String get jochenNoAccounts => 'No accounts on this server';

  @override
  String get jochenInvalidUrl => 'Enter a valid HTTPS server address';

  @override
  String get jochenMissingToken => 'Enter the access token';

  @override
  String get jochenInCall => 'Try again after the call';

  @override
  String get jochenRefresh => 'Refresh connection status';

  @override
  String get jochenSimulatorNote =>
      'Push tokens require an Apple-signed app and a supported device. TestFlight uses the production push environment.';

  @override
  String get jochenNotificationsDenied =>
      'Enable notifications for Rindt in iOS Settings.';

  @override
  String get jochenLogin => 'Sign in with Jochen';

  @override
  String get jochenPhoneLogin => 'Phone sign-in';

  @override
  String get jochenUpload => 'Sync to Jochen';

  @override
  String get jochenUploadAndConnect => 'Upload accounts and connect';

  @override
  String get jochenUseServerAccounts => 'Use server accounts';

  @override
  String get jochenPendingAccounts => 'Accounts to sync';

  @override
  String get jochenSynced => 'Synced';

  @override
  String get jochenNothingToUpload => 'No accounts to sync';

  @override
  String get jochenVerifyAccount => 'Verify the accounts that need syncing';

  @override
  String get jochenInvalidToken => 'Incorrect access token';

  @override
  String get jochenUpdateServer => 'Update your Jochen server';

  @override
  String get jochenInvalidResponse => 'Invalid server response';

  @override
  String get jochenTlsError => 'Invalid server certificate';

  @override
  String get jochenConnectionFailed => 'Jochen connection failed';

  @override
  String get jochenDisconnected => 'Jochen disconnected';

  @override
  String get jochenConnecting => 'Connecting to Jochen';

  @override
  String get jochenConnection => 'Server connection';

  @override
  String get jochenNotifications => 'Notifications';

  @override
  String get jochenBackgroundCalls => 'Background calls';

  @override
  String get jochenEnabled => 'On';

  @override
  String get jochenDisabled => 'Off';

  @override
  String get jochenUnavailable => 'Unavailable';

  @override
  String get jochenOpenSettings => 'Open Settings';

  @override
  String get jochenSyncServerAccounts => 'Sync server accounts';

  @override
  String get jochenNotificationPermission => 'Notification permission';

  @override
  String get jochenPushService => 'Push service';

  @override
  String get jochenSaved => 'Saved';

  @override
  String get accountOperationInProgress =>
      'Wait for the current operation to finish';

  @override
  String get routerReconnecting => 'Voice disconnected, reconnecting…';

  @override
  String get jochenSyncPending => 'Waiting to sync';

  @override
  String get callMediaLocal => 'On-device audio';

  @override
  String get callMediaConnectingLocal => 'Connecting on-device audio';

  @override
  String get callMediaRelay => 'Server-relayed audio';

  @override
  String get callMediaConnectingRelay => 'Connecting server audio';

  @override
  String get connectionRetryingAutomatically => 'Retrying automatically';

  @override
  String get localTakeover => 'Take over locally';

  @override
  String get restoreServerReception => 'Restore server reception';

  @override
  String get localReception => 'Local reception enabled';

  @override
  String get serverReceptionPaused => 'Server reception paused';

  @override
  String get retryConnection => 'Retry connection';

  @override
  String get localDialOnDemand => 'Outgoing calls connect when you dial';

  @override
  String get waitingForServerReception => 'Waiting to restore server reception';

  @override
  String get serverReceptionReady => 'Server reception ready';

  @override
  String get restoringServerReception => 'Restoring server reception';

  @override
  String get serverReceptionRestoreFailed =>
      'Reception was not restored. Try again';

  @override
  String get restoreServerReceptionHint =>
      'Jochen will handle incoming calls again';

  @override
  String get restoreServerReceptionWhenConnected =>
      'Reception will be restored when Jochen reconnects';

  @override
  String get receptionOnOtherDevice => 'Reception is on another phone';

  @override
  String get retryServerReception => 'Retry restoration';

  @override
  String get callSettings => 'Call settings';

  @override
  String get defaultOutgoingNumber => 'Default outgoing number';

  @override
  String get outgoingNumber => 'Outgoing number';

  @override
  String get receiveOnThisPhone => 'Receive on this iPhone';

  @override
  String get incomingDisabled => 'Incoming calls disabled on this iPhone';

  @override
  String get incomingViaTelegram => 'Incoming calls go to Telegram';

  @override
  String get incomingNotForwarded => 'Incoming calls are not forwarded';

  @override
  String get incomingPreferenceFailed =>
      'Could not save. Check your connection and try again.';

  @override
  String get outgoingPreparing => 'Preparing your call';

  @override
  String get recordings => 'Recordings';

  @override
  String get callRecording => 'Call recording';

  @override
  String get noRecordings => 'No recordings';

  @override
  String get playRecording => 'Play';

  @override
  String get exportRecording => 'Export';

  @override
  String get viewRecordings => 'View recordings';

  @override
  String get recordingIncomplete => 'Recording incomplete';

  @override
  String get recordingWaitForCall => 'Play or export after the call ends';

  @override
  String get recordingFileMissing => 'Recording file not found';

  @override
  String get recordingOpenFailed => 'Could not open the recording. Try again.';

  @override
  String get callDiagnostics => 'Call diagnostics';

  @override
  String get callDiagnosticsHint =>
      'Enable, reproduce the issue, then disable and export.';

  @override
  String get exportCallDiagnostics => 'Export diagnostics';

  @override
  String get callDiagnosticsLoadFailed =>
      'Could not load diagnostics. Try again.';

  @override
  String get callDiagnosticsChangeFailed =>
      'Could not save the diagnostic setting. Try again.';

  @override
  String get callDiagnosticsExportFailed =>
      'Could not export diagnostics. Try again.';

  @override
  String get smsSelect => 'Select';

  @override
  String get smsSelectAll => 'Select All';

  @override
  String get smsDeselectAll => 'Deselect All';

  @override
  String get smsDelete => 'Delete';

  @override
  String get smsCopy => 'Copy';

  @override
  String smsSelectedCount(int count) {
    return '$count selected';
  }

  @override
  String smsDeleteCount(int count) {
    return 'Delete $count messages?';
  }

  @override
  String get smsDeleteLocalOnly =>
      'These messages will be removed from this device.';

  @override
  String get smsDeleteFailed => 'Could not delete messages. Please try again.';

  @override
  String get dialAreaCodeReminder => 'Remember to include the local area code.';

  @override
  String get prepareOutgoingCall => 'Prepare calls';

  @override
  String get preparingOutgoingCall => 'Preparing calls…';

  @override
  String outgoingReadyCountdown(String time) {
    return 'Ready to call. Return to server in $time';
  }

  @override
  String get jochenDeviceKey => 'Device key';

  @override
  String get jochenDeviceKeyHelp =>
      'Get a key for this phone, then link its numbers on the server’s iOS page.';

  @override
  String get jochenGetDeviceKey => 'Get device key';

  @override
  String get jochenCopyDeviceKey => 'Copy device key';

  @override
  String get jochenDeviceKeyCopied => 'Device key copied';

  @override
  String get jochenPairingPending =>
      'Copy this device key and link its numbers on the server’s iOS page, then connect.';

  @override
  String get jochenRegistrationLimit =>
      'Too many device registrations. Try later or contact the administrator.';
}

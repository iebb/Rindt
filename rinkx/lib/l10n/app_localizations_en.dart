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
  String get signInSubtitle => 'Use your mainland China mobile number.';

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
  String get voice => 'Voice';

  @override
  String get accounts => 'Accounts';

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
      'On iPhone, open Settings > Cellular, select this SIM, and turn on Data Roaming. Return to Rindt when finished. iOS does not allow Rindt to change this setting for you.';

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
  String get justalkRouter => 'Justalk router';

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
  String get routerOnline => 'Router online';

  @override
  String get routerConnecting => 'Router connecting…';

  @override
  String get routerOffline => 'Router offline';

  @override
  String get routerFailed => 'Router failed';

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
  String get jochenToken => 'Device access token';

  @override
  String get jochenTokenHint => 'Copy from the Jochen web page';

  @override
  String get jochenSave => 'Save and connect';

  @override
  String get jochenRemove => 'Remove server';

  @override
  String get jochenDirect => 'Direct connection';

  @override
  String get jochenConnected => 'Connected to Jochen';

  @override
  String get jochenConfigured => 'Configured; waiting for connection';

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
  String get jochenCallkit => 'System call interface (CallKit)';

  @override
  String get jochenCallkitHelp =>
      'CallKit may be unavailable in some regions. Calls can still use the in-app interface.';

  @override
  String get jochenAccounts => 'Subscribed numbers';

  @override
  String get jochenAccountsHelp =>
      'Your signed-in numbers are registered with Jochen. Import the same accounts on the server first.';

  @override
  String get jochenNoAccounts => 'Sign in to add a number.';

  @override
  String get jochenInvalidUrl =>
      'Enter an HTTPS address without a path, query, or password. HTTP is allowed for localhost testing.';

  @override
  String get jochenMissingToken => 'Enter the device access token from Jochen.';

  @override
  String get jochenInCall =>
      'Finish the current call before changing the server.';

  @override
  String get jochenRefresh => 'Refresh connection status';

  @override
  String get jochenSimulatorNote =>
      'Push tokens require an Apple-signed app and a supported device. TestFlight uses the production push environment.';

  @override
  String get jochenNotificationsDenied =>
      'Enable notifications for Rindt in iOS Settings.';
}

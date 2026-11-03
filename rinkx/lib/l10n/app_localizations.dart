import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_zh.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of L10n
/// returned by `L10n.of(context)`.
///
/// Applications need to include `L10n.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: L10n.localizationsDelegates,
///   supportedLocales: L10n.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the L10n.supportedLocales
/// property.
abstract class L10n {
  L10n(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static L10n of(BuildContext context) {
    return Localizations.of<L10n>(context, L10n)!;
  }

  static const LocalizationsDelegate<L10n> delegate = _L10nDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('zh'),
  ];

  /// No description provided for @appName.
  ///
  /// In en, this message translates to:
  /// **'Rindt'**
  String get appName;

  /// No description provided for @signIn.
  ///
  /// In en, this message translates to:
  /// **'Sign in'**
  String get signIn;

  /// No description provided for @addAccount.
  ///
  /// In en, this message translates to:
  /// **'Add account'**
  String get addAccount;

  /// No description provided for @welcome.
  ///
  /// In en, this message translates to:
  /// **'Welcome to Rindt'**
  String get welcome;

  /// No description provided for @reloginSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Sign in again to renew this account\'s session.'**
  String get reloginSubtitle;

  /// No description provided for @mobile.
  ///
  /// In en, this message translates to:
  /// **'Mobile'**
  String get mobile;

  /// No description provided for @smsCode.
  ///
  /// In en, this message translates to:
  /// **'SMS code'**
  String get smsCode;

  /// No description provided for @password.
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get password;

  /// No description provided for @sendCode.
  ///
  /// In en, this message translates to:
  /// **'Send code'**
  String get sendCode;

  /// No description provided for @resendIn.
  ///
  /// In en, this message translates to:
  /// **'Resend in {seconds}s'**
  String resendIn(int seconds);

  /// No description provided for @continueAction.
  ///
  /// In en, this message translates to:
  /// **'Continue'**
  String get continueAction;

  /// No description provided for @signInWithPassword.
  ///
  /// In en, this message translates to:
  /// **'Use password'**
  String get signInWithPassword;

  /// No description provided for @signInWithSms.
  ///
  /// In en, this message translates to:
  /// **'Use SMS code'**
  String get signInWithSms;

  /// No description provided for @enterMobile.
  ///
  /// In en, this message translates to:
  /// **'Enter an 11-digit mobile number'**
  String get enterMobile;

  /// No description provided for @enterSmsCode.
  ///
  /// In en, this message translates to:
  /// **'Enter the SMS code'**
  String get enterSmsCode;

  /// No description provided for @enterPassword.
  ///
  /// In en, this message translates to:
  /// **'Enter password'**
  String get enterPassword;

  /// No description provided for @openingCaptcha.
  ///
  /// In en, this message translates to:
  /// **'Opening captcha…'**
  String get openingCaptcha;

  /// No description provided for @captchaCancelled.
  ///
  /// In en, this message translates to:
  /// **'Captcha cancelled'**
  String get captchaCancelled;

  /// No description provided for @sendingCode.
  ///
  /// In en, this message translates to:
  /// **'Sending code…'**
  String get sendingCode;

  /// No description provided for @codeSent.
  ///
  /// In en, this message translates to:
  /// **'Code sent'**
  String get codeSent;

  /// No description provided for @slideToVerify.
  ///
  /// In en, this message translates to:
  /// **'Slide to verify'**
  String get slideToVerify;

  /// No description provided for @captchaFailed.
  ///
  /// In en, this message translates to:
  /// **'Captcha failed to load.'**
  String get captchaFailed;

  /// No description provided for @skip.
  ///
  /// In en, this message translates to:
  /// **'Skip'**
  String get skip;

  /// No description provided for @loadingCaptcha.
  ///
  /// In en, this message translates to:
  /// **'Loading captcha…'**
  String get loadingCaptcha;

  /// No description provided for @messages.
  ///
  /// In en, this message translates to:
  /// **'Messages'**
  String get messages;

  /// No description provided for @allInboxes.
  ///
  /// In en, this message translates to:
  /// **'All inboxes'**
  String get allInboxes;

  /// No description provided for @voice.
  ///
  /// In en, this message translates to:
  /// **'Voice'**
  String get voice;

  /// No description provided for @accounts.
  ///
  /// In en, this message translates to:
  /// **'Accounts'**
  String get accounts;

  /// No description provided for @searchMessages.
  ///
  /// In en, this message translates to:
  /// **'Search messages'**
  String get searchMessages;

  /// No description provided for @noSearchResults.
  ///
  /// In en, this message translates to:
  /// **'No results'**
  String get noSearchResults;

  /// No description provided for @noMessages.
  ///
  /// In en, this message translates to:
  /// **'No messages yet'**
  String get noMessages;

  /// No description provided for @noMessagesHint.
  ///
  /// In en, this message translates to:
  /// **'History and new SMS appear here after the number is parked.'**
  String get noMessagesHint;

  /// No description provided for @syncLive.
  ///
  /// In en, this message translates to:
  /// **'Live'**
  String get syncLive;

  /// No description provided for @syncConnecting.
  ///
  /// In en, this message translates to:
  /// **'Connecting…'**
  String get syncConnecting;

  /// No description provided for @syncOffline.
  ///
  /// In en, this message translates to:
  /// **'Offline'**
  String get syncOffline;

  /// No description provided for @numberParking.
  ///
  /// In en, this message translates to:
  /// **'Number parking'**
  String get numberParking;

  /// No description provided for @numberParkingZh.
  ///
  /// In en, this message translates to:
  /// **'号码托管'**
  String get numberParkingZh;

  /// No description provided for @parkingOn.
  ///
  /// In en, this message translates to:
  /// **'Incoming calls and SMS for this number are parked on this device.'**
  String get parkingOn;

  /// No description provided for @parkingOff.
  ///
  /// In en, this message translates to:
  /// **'Parking is off for this number.'**
  String get parkingOff;

  /// No description provided for @deviceVerified.
  ///
  /// In en, this message translates to:
  /// **'Device verified'**
  String get deviceVerified;

  /// No description provided for @deviceUnverified.
  ///
  /// In en, this message translates to:
  /// **'Verification required'**
  String get deviceUnverified;

  /// No description provided for @verifyDevice.
  ///
  /// In en, this message translates to:
  /// **'Verify device'**
  String get verifyDevice;

  /// No description provided for @phonePermission.
  ///
  /// In en, this message translates to:
  /// **'Phone permission'**
  String get phonePermission;

  /// No description provided for @phonePermissionBody.
  ///
  /// In en, this message translates to:
  /// **'To complete security verification, Rindt needs phone permission to confirm that the managed number is active on this device. This currently supports mainland China Mobile numbers.'**
  String get phonePermissionBody;

  /// No description provided for @notNow.
  ///
  /// In en, this message translates to:
  /// **'Not now'**
  String get notNow;

  /// No description provided for @authorize.
  ///
  /// In en, this message translates to:
  /// **'Authorize'**
  String get authorize;

  /// No description provided for @trustedHint.
  ///
  /// In en, this message translates to:
  /// **'This device can control parking.'**
  String get trustedHint;

  /// No description provided for @untrustedHint.
  ///
  /// In en, this message translates to:
  /// **'Authorize phone access to confirm that the managed China Mobile number is active on this device.'**
  String get untrustedHint;

  /// No description provided for @enableRoamingTitle.
  ///
  /// In en, this message translates to:
  /// **'Turn on data roaming'**
  String get enableRoamingTitle;

  /// No description provided for @enableRoamingBody.
  ///
  /// In en, this message translates to:
  /// **'Turn on data roaming for this SIM, then continue. Rindt uses the mobile network to verify that this number is active on this device before enabling parking.'**
  String get enableRoamingBody;

  /// No description provided for @enableRoamingManuallyTitle.
  ///
  /// In en, this message translates to:
  /// **'Turn on data roaming manually'**
  String get enableRoamingManuallyTitle;

  /// No description provided for @enableRoamingManuallyBody.
  ///
  /// In en, this message translates to:
  /// **'On iPhone, open Settings > Cellular, select this SIM, and turn on Data Roaming. Return to Rindt when finished.'**
  String get enableRoamingManuallyBody;

  /// No description provided for @dataRoamingEnabled.
  ///
  /// In en, this message translates to:
  /// **'I\'ve turned it on'**
  String get dataRoamingEnabled;

  /// No description provided for @operationFailed.
  ///
  /// In en, this message translates to:
  /// **'Operation failed'**
  String get operationFailed;

  /// No description provided for @operationFailedBody.
  ///
  /// In en, this message translates to:
  /// **'The request could not be completed. Check your connection and try again.'**
  String get operationFailedBody;

  /// No description provided for @ok.
  ///
  /// In en, this message translates to:
  /// **'OK'**
  String get ok;

  /// No description provided for @justalkRouter.
  ///
  /// In en, this message translates to:
  /// **'Voice and messages'**
  String get justalkRouter;

  /// No description provided for @connectRouter.
  ///
  /// In en, this message translates to:
  /// **'Connect'**
  String get connectRouter;

  /// No description provided for @voiceConnecting.
  ///
  /// In en, this message translates to:
  /// **'Connecting voice…'**
  String get voiceConnecting;

  /// No description provided for @retry.
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get retry;

  /// No description provided for @enterNumber.
  ///
  /// In en, this message translates to:
  /// **'Enter a number'**
  String get enterNumber;

  /// No description provided for @callDialing.
  ///
  /// In en, this message translates to:
  /// **'Dialing…'**
  String get callDialing;

  /// No description provided for @callRinging.
  ///
  /// In en, this message translates to:
  /// **'Ringing…'**
  String get callRinging;

  /// No description provided for @callConnecting.
  ///
  /// In en, this message translates to:
  /// **'Connecting…'**
  String get callConnecting;

  /// No description provided for @callConnected.
  ///
  /// In en, this message translates to:
  /// **'Connected'**
  String get callConnected;

  /// No description provided for @callEnded.
  ///
  /// In en, this message translates to:
  /// **'Call ended'**
  String get callEnded;

  /// No description provided for @callIncoming.
  ///
  /// In en, this message translates to:
  /// **'Incoming call'**
  String get callIncoming;

  /// No description provided for @answerCall.
  ///
  /// In en, this message translates to:
  /// **'Answer'**
  String get answerCall;

  /// No description provided for @declineCall.
  ///
  /// In en, this message translates to:
  /// **'Decline'**
  String get declineCall;

  /// No description provided for @mute.
  ///
  /// In en, this message translates to:
  /// **'Mute'**
  String get mute;

  /// No description provided for @record.
  ///
  /// In en, this message translates to:
  /// **'Record'**
  String get record;

  /// No description provided for @recording.
  ///
  /// In en, this message translates to:
  /// **'Recording'**
  String get recording;

  /// No description provided for @speaker.
  ///
  /// In en, this message translates to:
  /// **'Speaker'**
  String get speaker;

  /// No description provided for @earpiece.
  ///
  /// In en, this message translates to:
  /// **'Earpiece'**
  String get earpiece;

  /// No description provided for @audioOutput.
  ///
  /// In en, this message translates to:
  /// **'Audio output'**
  String get audioOutput;

  /// No description provided for @keypad.
  ///
  /// In en, this message translates to:
  /// **'Keypad'**
  String get keypad;

  /// No description provided for @backToCall.
  ///
  /// In en, this message translates to:
  /// **'Back to call'**
  String get backToCall;

  /// No description provided for @hangUp.
  ///
  /// In en, this message translates to:
  /// **'End call'**
  String get hangUp;

  /// No description provided for @callHistory.
  ///
  /// In en, this message translates to:
  /// **'Call history'**
  String get callHistory;

  /// No description provided for @incomingCallType.
  ///
  /// In en, this message translates to:
  /// **'Incoming'**
  String get incomingCallType;

  /// No description provided for @outgoingCallType.
  ///
  /// In en, this message translates to:
  /// **'Outgoing'**
  String get outgoingCallType;

  /// No description provided for @callDuration.
  ///
  /// In en, this message translates to:
  /// **'Duration'**
  String get callDuration;

  /// No description provided for @callNotConnected.
  ///
  /// In en, this message translates to:
  /// **'Not connected'**
  String get callNotConnected;

  /// No description provided for @missedCallType.
  ///
  /// In en, this message translates to:
  /// **'Missed call'**
  String get missedCallType;

  /// No description provided for @durationNotRecorded.
  ///
  /// In en, this message translates to:
  /// **'Not recorded'**
  String get durationNotRecorded;

  /// No description provided for @callHistoryHint.
  ///
  /// In en, this message translates to:
  /// **'Tap a record to fill the dial pad'**
  String get callHistoryHint;

  /// No description provided for @recentCalls.
  ///
  /// In en, this message translates to:
  /// **'Recent'**
  String get recentCalls;

  /// No description provided for @noRecentCalls.
  ///
  /// In en, this message translates to:
  /// **'No recent calls'**
  String get noRecentCalls;

  /// No description provided for @deleteDigit.
  ///
  /// In en, this message translates to:
  /// **'Delete digit'**
  String get deleteDigit;

  /// No description provided for @language.
  ///
  /// In en, this message translates to:
  /// **'Language'**
  String get language;

  /// No description provided for @preferences.
  ///
  /// In en, this message translates to:
  /// **'Preferences'**
  String get preferences;

  /// No description provided for @appearance.
  ///
  /// In en, this message translates to:
  /// **'Appearance'**
  String get appearance;

  /// No description provided for @darkMode.
  ///
  /// In en, this message translates to:
  /// **'Dark mode'**
  String get darkMode;

  /// No description provided for @lightMode.
  ///
  /// In en, this message translates to:
  /// **'Light mode'**
  String get lightMode;

  /// No description provided for @followSystem.
  ///
  /// In en, this message translates to:
  /// **'Follow system'**
  String get followSystem;

  /// No description provided for @english.
  ///
  /// In en, this message translates to:
  /// **'English'**
  String get english;

  /// No description provided for @simplifiedChinese.
  ///
  /// In en, this message translates to:
  /// **'Simplified Chinese'**
  String get simplifiedChinese;

  /// No description provided for @active.
  ///
  /// In en, this message translates to:
  /// **'Active'**
  String get active;

  /// No description provided for @relogin.
  ///
  /// In en, this message translates to:
  /// **'Sign in again'**
  String get relogin;

  /// No description provided for @loginExpired.
  ///
  /// In en, this message translates to:
  /// **'Login expired'**
  String get loginExpired;

  /// No description provided for @routerOnline.
  ///
  /// In en, this message translates to:
  /// **'Voice connected'**
  String get routerOnline;

  /// No description provided for @connectionConnected.
  ///
  /// In en, this message translates to:
  /// **'Connected'**
  String get connectionConnected;

  /// No description provided for @connectionDisconnected.
  ///
  /// In en, this message translates to:
  /// **'Disconnected'**
  String get connectionDisconnected;

  /// No description provided for @routerConnecting.
  ///
  /// In en, this message translates to:
  /// **'Voice disconnected, connecting…'**
  String get routerConnecting;

  /// No description provided for @routerOffline.
  ///
  /// In en, this message translates to:
  /// **'Voice disconnected'**
  String get routerOffline;

  /// No description provided for @callAvailable.
  ///
  /// In en, this message translates to:
  /// **'Calls available'**
  String get callAvailable;

  /// No description provided for @callUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Calls unavailable'**
  String get callUnavailable;

  /// No description provided for @routerFailed.
  ///
  /// In en, this message translates to:
  /// **'Voice connection failed'**
  String get routerFailed;

  /// No description provided for @useAccount.
  ///
  /// In en, this message translates to:
  /// **'Use'**
  String get useAccount;

  /// No description provided for @exportJson.
  ///
  /// In en, this message translates to:
  /// **'Export'**
  String get exportJson;

  /// No description provided for @importJson.
  ///
  /// In en, this message translates to:
  /// **'Import'**
  String get importJson;

  /// No description provided for @removeCurrent.
  ///
  /// In en, this message translates to:
  /// **'Remove current'**
  String get removeCurrent;

  /// No description provided for @switchAccount.
  ///
  /// In en, this message translates to:
  /// **'Switch account'**
  String get switchAccount;

  /// No description provided for @cancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get cancel;

  /// No description provided for @today.
  ///
  /// In en, this message translates to:
  /// **'Today'**
  String get today;

  /// No description provided for @yesterday.
  ///
  /// In en, this message translates to:
  /// **'Yesterday'**
  String get yesterday;

  /// No description provided for @jochenServer.
  ///
  /// In en, this message translates to:
  /// **'Jochen server'**
  String get jochenServer;

  /// No description provided for @jochenDescription.
  ///
  /// In en, this message translates to:
  /// **'Optional: receive incoming calls and SMS while Rindt is in the background. Without Jochen, Rindt connects directly while running.'**
  String get jochenDescription;

  /// No description provided for @jochenUrl.
  ///
  /// In en, this message translates to:
  /// **'Server address'**
  String get jochenUrl;

  /// No description provided for @jochenToken.
  ///
  /// In en, this message translates to:
  /// **'Device key'**
  String get jochenToken;

  /// No description provided for @jochenTokenHint.
  ///
  /// In en, this message translates to:
  /// **'Copy from the Jochen web page'**
  String get jochenTokenHint;

  /// No description provided for @jochenSave.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get jochenSave;

  /// No description provided for @jochenRemove.
  ///
  /// In en, this message translates to:
  /// **'Sign out of Jochen'**
  String get jochenRemove;

  /// No description provided for @jochenDirect.
  ///
  /// In en, this message translates to:
  /// **'Direct connection'**
  String get jochenDirect;

  /// No description provided for @jochenConnected.
  ///
  /// In en, this message translates to:
  /// **'Jochen connected'**
  String get jochenConnected;

  /// No description provided for @jochenConfigured.
  ///
  /// In en, this message translates to:
  /// **'Disconnected'**
  String get jochenConfigured;

  /// No description provided for @jochenPushPermission.
  ///
  /// In en, this message translates to:
  /// **'Enable notifications'**
  String get jochenPushPermission;

  /// No description provided for @jochenApnsReady.
  ///
  /// In en, this message translates to:
  /// **'Notification token registered'**
  String get jochenApnsReady;

  /// No description provided for @jochenApnsPending.
  ///
  /// In en, this message translates to:
  /// **'Notification token not available yet'**
  String get jochenApnsPending;

  /// No description provided for @jochenVoipReady.
  ///
  /// In en, this message translates to:
  /// **'Incoming call token registered'**
  String get jochenVoipReady;

  /// No description provided for @jochenVoipPending.
  ///
  /// In en, this message translates to:
  /// **'Incoming call token not available yet'**
  String get jochenVoipPending;

  /// No description provided for @jochenCallkit.
  ///
  /// In en, this message translates to:
  /// **'System calls (CallKit)'**
  String get jochenCallkit;

  /// No description provided for @jochenCallkitHelp.
  ///
  /// In en, this message translates to:
  /// **'CallKit may be unavailable in some regions. Calls can still use the in-app interface.'**
  String get jochenCallkitHelp;

  /// No description provided for @jochenAccounts.
  ///
  /// In en, this message translates to:
  /// **'Server accounts'**
  String get jochenAccounts;

  /// No description provided for @jochenAccountsHelp.
  ///
  /// In en, this message translates to:
  /// **'Your signed-in numbers are registered with Jochen. Import the same accounts on the server first.'**
  String get jochenAccountsHelp;

  /// No description provided for @jochenNoAccounts.
  ///
  /// In en, this message translates to:
  /// **'No accounts on this server'**
  String get jochenNoAccounts;

  /// No description provided for @jochenInvalidUrl.
  ///
  /// In en, this message translates to:
  /// **'Enter a valid HTTPS server address'**
  String get jochenInvalidUrl;

  /// No description provided for @jochenMissingToken.
  ///
  /// In en, this message translates to:
  /// **'Enter the access token'**
  String get jochenMissingToken;

  /// No description provided for @jochenInCall.
  ///
  /// In en, this message translates to:
  /// **'Try again after the call'**
  String get jochenInCall;

  /// No description provided for @jochenRefresh.
  ///
  /// In en, this message translates to:
  /// **'Refresh connection status'**
  String get jochenRefresh;

  /// No description provided for @jochenSimulatorNote.
  ///
  /// In en, this message translates to:
  /// **'Push tokens require an Apple-signed app and a supported device. TestFlight uses the production push environment.'**
  String get jochenSimulatorNote;

  /// No description provided for @jochenNotificationsDenied.
  ///
  /// In en, this message translates to:
  /// **'Enable notifications for Rindt in iOS Settings.'**
  String get jochenNotificationsDenied;

  /// No description provided for @jochenLogin.
  ///
  /// In en, this message translates to:
  /// **'Sign in with Jochen'**
  String get jochenLogin;

  /// No description provided for @jochenPhoneLogin.
  ///
  /// In en, this message translates to:
  /// **'Phone sign-in'**
  String get jochenPhoneLogin;

  /// No description provided for @jochenUpload.
  ///
  /// In en, this message translates to:
  /// **'Sync to Jochen'**
  String get jochenUpload;

  /// No description provided for @jochenUploadAndConnect.
  ///
  /// In en, this message translates to:
  /// **'Upload accounts and connect'**
  String get jochenUploadAndConnect;

  /// No description provided for @jochenUseServerAccounts.
  ///
  /// In en, this message translates to:
  /// **'Use server accounts'**
  String get jochenUseServerAccounts;

  /// No description provided for @jochenPendingAccounts.
  ///
  /// In en, this message translates to:
  /// **'Accounts to sync'**
  String get jochenPendingAccounts;

  /// No description provided for @jochenSynced.
  ///
  /// In en, this message translates to:
  /// **'Synced'**
  String get jochenSynced;

  /// No description provided for @jochenNothingToUpload.
  ///
  /// In en, this message translates to:
  /// **'No accounts to sync'**
  String get jochenNothingToUpload;

  /// No description provided for @jochenVerifyAccount.
  ///
  /// In en, this message translates to:
  /// **'Verify the accounts that need syncing'**
  String get jochenVerifyAccount;

  /// No description provided for @jochenInvalidToken.
  ///
  /// In en, this message translates to:
  /// **'Incorrect access token'**
  String get jochenInvalidToken;

  /// No description provided for @jochenUpdateServer.
  ///
  /// In en, this message translates to:
  /// **'Update your Jochen server'**
  String get jochenUpdateServer;

  /// No description provided for @jochenInvalidResponse.
  ///
  /// In en, this message translates to:
  /// **'Invalid server response'**
  String get jochenInvalidResponse;

  /// No description provided for @jochenTlsError.
  ///
  /// In en, this message translates to:
  /// **'Invalid server certificate'**
  String get jochenTlsError;

  /// No description provided for @jochenConnectionFailed.
  ///
  /// In en, this message translates to:
  /// **'Jochen connection failed'**
  String get jochenConnectionFailed;

  /// No description provided for @jochenDisconnected.
  ///
  /// In en, this message translates to:
  /// **'Jochen disconnected'**
  String get jochenDisconnected;

  /// No description provided for @jochenConnecting.
  ///
  /// In en, this message translates to:
  /// **'Connecting to Jochen'**
  String get jochenConnecting;

  /// No description provided for @jochenConnection.
  ///
  /// In en, this message translates to:
  /// **'Server connection'**
  String get jochenConnection;

  /// No description provided for @jochenNotifications.
  ///
  /// In en, this message translates to:
  /// **'Notifications'**
  String get jochenNotifications;

  /// No description provided for @jochenBackgroundCalls.
  ///
  /// In en, this message translates to:
  /// **'Background calls'**
  String get jochenBackgroundCalls;

  /// No description provided for @jochenEnabled.
  ///
  /// In en, this message translates to:
  /// **'On'**
  String get jochenEnabled;

  /// No description provided for @jochenDisabled.
  ///
  /// In en, this message translates to:
  /// **'Off'**
  String get jochenDisabled;

  /// No description provided for @jochenUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Unavailable'**
  String get jochenUnavailable;

  /// No description provided for @jochenOpenSettings.
  ///
  /// In en, this message translates to:
  /// **'Open Settings'**
  String get jochenOpenSettings;

  /// No description provided for @jochenSyncServerAccounts.
  ///
  /// In en, this message translates to:
  /// **'Sync server accounts'**
  String get jochenSyncServerAccounts;

  /// No description provided for @jochenNotificationPermission.
  ///
  /// In en, this message translates to:
  /// **'Notification permission'**
  String get jochenNotificationPermission;

  /// No description provided for @jochenPushService.
  ///
  /// In en, this message translates to:
  /// **'Push service'**
  String get jochenPushService;

  /// No description provided for @jochenSaved.
  ///
  /// In en, this message translates to:
  /// **'Saved'**
  String get jochenSaved;

  /// No description provided for @accountOperationInProgress.
  ///
  /// In en, this message translates to:
  /// **'Wait for the current operation to finish'**
  String get accountOperationInProgress;

  /// No description provided for @routerReconnecting.
  ///
  /// In en, this message translates to:
  /// **'Voice disconnected, reconnecting…'**
  String get routerReconnecting;

  /// No description provided for @jochenSyncPending.
  ///
  /// In en, this message translates to:
  /// **'Waiting to sync'**
  String get jochenSyncPending;

  /// No description provided for @callMediaLocal.
  ///
  /// In en, this message translates to:
  /// **'On-device audio'**
  String get callMediaLocal;

  /// No description provided for @callMediaConnectingLocal.
  ///
  /// In en, this message translates to:
  /// **'Connecting on-device audio'**
  String get callMediaConnectingLocal;

  /// No description provided for @callMediaRelay.
  ///
  /// In en, this message translates to:
  /// **'Server-relayed audio'**
  String get callMediaRelay;

  /// No description provided for @callMediaConnectingRelay.
  ///
  /// In en, this message translates to:
  /// **'Connecting server audio'**
  String get callMediaConnectingRelay;

  /// No description provided for @connectionRetryingAutomatically.
  ///
  /// In en, this message translates to:
  /// **'Retrying automatically'**
  String get connectionRetryingAutomatically;

  /// No description provided for @localTakeover.
  ///
  /// In en, this message translates to:
  /// **'Take over locally'**
  String get localTakeover;

  /// No description provided for @restoreServerReception.
  ///
  /// In en, this message translates to:
  /// **'Restore server reception'**
  String get restoreServerReception;

  /// No description provided for @localReception.
  ///
  /// In en, this message translates to:
  /// **'Local reception enabled'**
  String get localReception;

  /// No description provided for @serverReceptionPaused.
  ///
  /// In en, this message translates to:
  /// **'Server reception paused'**
  String get serverReceptionPaused;

  /// No description provided for @retryConnection.
  ///
  /// In en, this message translates to:
  /// **'Retry connection'**
  String get retryConnection;

  /// No description provided for @localDialOnDemand.
  ///
  /// In en, this message translates to:
  /// **'Outgoing calls connect when you dial'**
  String get localDialOnDemand;

  /// No description provided for @waitingForServerReception.
  ///
  /// In en, this message translates to:
  /// **'Waiting to restore server reception'**
  String get waitingForServerReception;

  /// No description provided for @serverReceptionReady.
  ///
  /// In en, this message translates to:
  /// **'Server reception ready'**
  String get serverReceptionReady;

  /// No description provided for @restoringServerReception.
  ///
  /// In en, this message translates to:
  /// **'Restoring server reception'**
  String get restoringServerReception;

  /// No description provided for @serverReceptionRestoreFailed.
  ///
  /// In en, this message translates to:
  /// **'Reception was not restored. Try again'**
  String get serverReceptionRestoreFailed;

  /// No description provided for @restoreServerReceptionHint.
  ///
  /// In en, this message translates to:
  /// **'Jochen will handle incoming calls again'**
  String get restoreServerReceptionHint;

  /// No description provided for @restoreServerReceptionWhenConnected.
  ///
  /// In en, this message translates to:
  /// **'Reception will be restored when Jochen reconnects'**
  String get restoreServerReceptionWhenConnected;

  /// No description provided for @receptionOnOtherDevice.
  ///
  /// In en, this message translates to:
  /// **'Reception is on another phone'**
  String get receptionOnOtherDevice;

  /// No description provided for @retryServerReception.
  ///
  /// In en, this message translates to:
  /// **'Retry restoration'**
  String get retryServerReception;

  /// No description provided for @callSettings.
  ///
  /// In en, this message translates to:
  /// **'Call settings'**
  String get callSettings;

  /// No description provided for @defaultOutgoingNumber.
  ///
  /// In en, this message translates to:
  /// **'Default outgoing number'**
  String get defaultOutgoingNumber;

  /// No description provided for @outgoingNumber.
  ///
  /// In en, this message translates to:
  /// **'Outgoing number'**
  String get outgoingNumber;

  /// No description provided for @receiveOnThisPhone.
  ///
  /// In en, this message translates to:
  /// **'Receive on this iPhone'**
  String get receiveOnThisPhone;

  /// No description provided for @incomingDisabled.
  ///
  /// In en, this message translates to:
  /// **'Incoming calls disabled on this iPhone'**
  String get incomingDisabled;

  /// No description provided for @incomingViaTelegram.
  ///
  /// In en, this message translates to:
  /// **'Incoming calls go to Telegram'**
  String get incomingViaTelegram;

  /// No description provided for @incomingNotForwarded.
  ///
  /// In en, this message translates to:
  /// **'Incoming calls are not forwarded'**
  String get incomingNotForwarded;

  /// No description provided for @incomingPreferenceFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save. Check your connection and try again.'**
  String get incomingPreferenceFailed;

  /// No description provided for @outgoingPreparing.
  ///
  /// In en, this message translates to:
  /// **'Preparing your call'**
  String get outgoingPreparing;

  /// No description provided for @recordings.
  ///
  /// In en, this message translates to:
  /// **'Recordings'**
  String get recordings;

  /// No description provided for @callRecording.
  ///
  /// In en, this message translates to:
  /// **'Call recording'**
  String get callRecording;

  /// No description provided for @noRecordings.
  ///
  /// In en, this message translates to:
  /// **'No recordings'**
  String get noRecordings;

  /// No description provided for @playRecording.
  ///
  /// In en, this message translates to:
  /// **'Play'**
  String get playRecording;

  /// No description provided for @exportRecording.
  ///
  /// In en, this message translates to:
  /// **'Export'**
  String get exportRecording;

  /// No description provided for @viewRecordings.
  ///
  /// In en, this message translates to:
  /// **'View recordings'**
  String get viewRecordings;

  /// No description provided for @recordingIncomplete.
  ///
  /// In en, this message translates to:
  /// **'Recording incomplete'**
  String get recordingIncomplete;

  /// No description provided for @recordingWaitForCall.
  ///
  /// In en, this message translates to:
  /// **'Play or export after the call ends'**
  String get recordingWaitForCall;

  /// No description provided for @recordingFileMissing.
  ///
  /// In en, this message translates to:
  /// **'Recording file not found'**
  String get recordingFileMissing;

  /// No description provided for @recordingOpenFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not open the recording. Try again.'**
  String get recordingOpenFailed;

  /// No description provided for @callDiagnostics.
  ///
  /// In en, this message translates to:
  /// **'Call diagnostics'**
  String get callDiagnostics;

  /// No description provided for @callDiagnosticsHint.
  ///
  /// In en, this message translates to:
  /// **'Enable, reproduce the issue, then disable and export.'**
  String get callDiagnosticsHint;

  /// No description provided for @exportCallDiagnostics.
  ///
  /// In en, this message translates to:
  /// **'Export diagnostics'**
  String get exportCallDiagnostics;

  /// No description provided for @callDiagnosticsLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load diagnostics. Try again.'**
  String get callDiagnosticsLoadFailed;

  /// No description provided for @callDiagnosticsChangeFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save the diagnostic setting. Try again.'**
  String get callDiagnosticsChangeFailed;

  /// No description provided for @callDiagnosticsExportFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not export diagnostics. Try again.'**
  String get callDiagnosticsExportFailed;

  /// No description provided for @smsSelect.
  ///
  /// In en, this message translates to:
  /// **'Select'**
  String get smsSelect;

  /// No description provided for @smsSelectAll.
  ///
  /// In en, this message translates to:
  /// **'Select All'**
  String get smsSelectAll;

  /// No description provided for @smsDeselectAll.
  ///
  /// In en, this message translates to:
  /// **'Deselect All'**
  String get smsDeselectAll;

  /// No description provided for @smsDelete.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get smsDelete;

  /// No description provided for @smsCopy.
  ///
  /// In en, this message translates to:
  /// **'Copy'**
  String get smsCopy;

  /// No description provided for @smsSelectedCount.
  ///
  /// In en, this message translates to:
  /// **'{count} selected'**
  String smsSelectedCount(int count);

  /// No description provided for @smsDeleteCount.
  ///
  /// In en, this message translates to:
  /// **'Delete {count} messages?'**
  String smsDeleteCount(int count);

  /// No description provided for @smsDeleteLocalOnly.
  ///
  /// In en, this message translates to:
  /// **'These messages will be removed from this device.'**
  String get smsDeleteLocalOnly;

  /// No description provided for @smsDeleteFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not delete messages. Please try again.'**
  String get smsDeleteFailed;

  /// No description provided for @dialAreaCodeReminder.
  ///
  /// In en, this message translates to:
  /// **'Remember to include the local area code.'**
  String get dialAreaCodeReminder;

  /// No description provided for @prepareOutgoingCall.
  ///
  /// In en, this message translates to:
  /// **'Prepare calls'**
  String get prepareOutgoingCall;

  /// No description provided for @preparingOutgoingCall.
  ///
  /// In en, this message translates to:
  /// **'Preparing calls…'**
  String get preparingOutgoingCall;

  /// No description provided for @outgoingReadyCountdown.
  ///
  /// In en, this message translates to:
  /// **'Ready to call. Return to server in {time}'**
  String outgoingReadyCountdown(String time);

  /// No description provided for @jochenDeviceKey.
  ///
  /// In en, this message translates to:
  /// **'Device key'**
  String get jochenDeviceKey;

  /// No description provided for @jochenDeviceKeyHelp.
  ///
  /// In en, this message translates to:
  /// **'Get a key for this phone, then link its numbers on the server’s iOS page.'**
  String get jochenDeviceKeyHelp;

  /// No description provided for @jochenGetDeviceKey.
  ///
  /// In en, this message translates to:
  /// **'Get device key'**
  String get jochenGetDeviceKey;

  /// No description provided for @jochenCopyDeviceKey.
  ///
  /// In en, this message translates to:
  /// **'Copy device key'**
  String get jochenCopyDeviceKey;

  /// No description provided for @jochenDeviceKeyCopied.
  ///
  /// In en, this message translates to:
  /// **'Device key copied'**
  String get jochenDeviceKeyCopied;

  /// No description provided for @jochenPairingPending.
  ///
  /// In en, this message translates to:
  /// **'Copy this device key and link its numbers on the server’s iOS page, then connect.'**
  String get jochenPairingPending;

  /// No description provided for @jochenRegistrationLimit.
  ///
  /// In en, this message translates to:
  /// **'Too many device registrations. Try later or contact the administrator.'**
  String get jochenRegistrationLimit;
}

class _L10nDelegate extends LocalizationsDelegate<L10n> {
  const _L10nDelegate();

  @override
  Future<L10n> load(Locale locale) {
    return SynchronousFuture<L10n>(lookupL10n(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'zh'].contains(locale.languageCode);

  @override
  bool shouldReload(_L10nDelegate old) => false;
}

L10n lookupL10n(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return L10nEn();
    case 'zh':
      return L10nZh();
  }

  throw FlutterError(
    'L10n.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}

class SavedAccount {
  const SavedAccount({
    required this.mobile,
    required this.countryCode,
    required this.httpToken,
    this.accountId = '',
    this.userId = '',
    this.phoneUuid = '',
    this.deviceId = '',
    this.sipPasswordEnc = '',
    this.phoneLoginToken = '',
    this.avatarUrl = '',
    this.label = '',
    this.csForward = '',
    this.authenticationCode = '',
    this.loginExpired = false,
    this.jochenUrl = '',
    this.pendingJochenSync = false,
  });

  final String mobile;
  final String countryCode;
  final String httpToken;
  final String accountId;
  final String userId;
  final String phoneUuid;
  final String deviceId;
  final String sipPasswordEnc;
  final String phoneLoginToken;
  final String avatarUrl;
  final String label;
  final String csForward;
  final String authenticationCode;
  final bool loginExpired;
  final String jochenUrl;
  final bool pendingJochenSync;

  bool get parkingOn => csForward == '2';
  bool get trusted => authenticationCode == '1';

  String get e164 {
    final number = mobile.trim().replaceAll(RegExp(r'\s'), '');
    final country = countryCode.replaceAll(RegExp(r'[+\s]'), '');
    final value = userId.replaceAll(RegExp(r'[\s-]'), '');
    if (value.startsWith('+') && value.endsWith(number)) return value;
    return '+$country$number';
  }

  /// The provider account ID and a national number are legacy aliases only.
  String get accountKey => e164;

  String get display => label.isNotEmpty ? label : mobile;

  Map<String, dynamic> toJson({bool includeLocalState = false}) => {
    'mobile': mobile,
    'country_code': countryCode,
    'http_token': httpToken,
    'accountid': accountId,
    'user_id': userId,
    'phone_uuid': phoneUuid,
    'device_id': deviceId,
    'sip_password_enc': sipPasswordEnc,
    'phone_login_token': phoneLoginToken,
    'avatar_url': avatarUrl,
    'label': label,
    'cs_forward': csForward,
    'authentication_code': authenticationCode,
    'login_expired': loginExpired,
    if (includeLocalState) 'jochen_url': jochenUrl,
    if (includeLocalState) 'pending_jochen_sync': pendingJochenSync,
  };

  factory SavedAccount.fromJson(Map<String, dynamic> j) {
    final account = j['account'] is Map
        ? Map<String, dynamic>.from(j['account'] as Map)
        : j;
    final device = j['device'] is Map
        ? Map<String, dynamic>.from(j['device'] as Map)
        : const <String, dynamic>{};
    final trustee = j['trusteeship'] is Map
        ? Map<String, dynamic>.from(j['trusteeship'] as Map)
        : const <String, dynamic>{};
    final sip = j['sip'] is Map
        ? Map<String, dynamic>.from(j['sip'] as Map)
        : const <String, dynamic>{};
    return SavedAccount(
      mobile: '${account['mobile'] ?? j['mobile'] ?? ''}',
      countryCode: '${account['country_code'] ?? j['country_code'] ?? '86'}',
      httpToken:
          '${account['http_token'] ?? j['http_token'] ?? j['token'] ?? ''}',
      accountId: '${account['accountid'] ?? j['accountid'] ?? ''}',
      userId: '${account['user_id'] ?? j['user_id'] ?? ''}',
      phoneUuid: '${device['phone_uuid'] ?? j['phone_uuid'] ?? ''}',
      deviceId:
          '${device['device_id'] ?? device['phone_uuid'] ?? j['device_id'] ?? ''}',
      sipPasswordEnc:
          '${trustee['sip_password_enc'] ?? j['sip_password_enc'] ?? ''}',
      phoneLoginToken:
          '${sip['phone_login_token'] ?? j['phone_login_token'] ?? ''}',
      avatarUrl: '${account['icon'] ?? j['avatar_url'] ?? j['icon'] ?? ''}',
      label: '${j['label'] ?? ''}',
      csForward: '${trustee['cs_forward'] ?? j['cs_forward'] ?? ''}',
      authenticationCode:
          '${trustee['authentication_code'] ?? j['authentication_code'] ?? ''}',
      loginExpired: j['login_expired'] == true,
      jochenUrl: '${j['jochen_url'] ?? ''}',
      pendingJochenSync: j['pending_jochen_sync'] == true,
    );
  }

  SavedAccount copyWith({
    String? httpToken,
    String? accountId,
    String? userId,
    String? phoneUuid,
    String? deviceId,
    String? sipPasswordEnc,
    String? phoneLoginToken,
    String? avatarUrl,
    String? label,
    String? csForward,
    String? authenticationCode,
    bool? loginExpired,
    String? jochenUrl,
    bool? pendingJochenSync,
  }) => SavedAccount(
    mobile: mobile,
    countryCode: countryCode,
    httpToken: httpToken ?? this.httpToken,
    accountId: accountId ?? this.accountId,
    userId: userId ?? this.userId,
    phoneUuid: phoneUuid ?? this.phoneUuid,
    deviceId: deviceId ?? this.deviceId,
    sipPasswordEnc: sipPasswordEnc ?? this.sipPasswordEnc,
    phoneLoginToken: phoneLoginToken ?? this.phoneLoginToken,
    avatarUrl: avatarUrl ?? this.avatarUrl,
    label: label ?? this.label,
    csForward: csForward ?? this.csForward,
    authenticationCode: authenticationCode ?? this.authenticationCode,
    loginExpired: loginExpired ?? this.loginExpired,
    jochenUrl: jochenUrl ?? this.jochenUrl,
    pendingJochenSync: pendingJochenSync ?? this.pendingJochenSync,
  );
}

/// Justalk / Juphoon voice path as captured from JegoTrip 8.8.4.0.
/// Port 10900 is Router RPC (ARCL), not SIP REGISTER.
class Justalk {
  static const appKey = '50f3e61050214e8e05a44095';
  static const sdk = 'JCSDK202502241';
  static const clientVer = 'common:3.5.2330';
  static const idTypePhone = 3;
  static const loginPreemptive = 1;
  static const server =
      'Router:tls -h awstlsa.jegotrip.com.cn -p 10900 -ri 30682;tls -h awstlsb.jegotrip.com.cn -p 10900 -ri 30692';
  static const tlsOnly = true;
  static const caAsset = 'certs/juphoon-ca.pem';
  static const caSha256 =
      '22:5B:01:C9:8A:80:FD:58:70:C0:FD:51:79:17:89:F6:75:05:AD:CA:2B:3D:B7:CC:52:69:28:5A:F5:11:F3:CC';
  static const leafCn = 'cloud.juphoon.com';
  static const leafSha256 =
      'EB:46:D5:27:81:CF:44:82:FB:A1:7C:24:E8:AD:A6:0D:91:01:A1:77:11:5A:B6:67:EE:E6:A0:95:7E:DE:6B:17';
  static const openssl = 'OpenSSL 1.1.1k TASSL 2.0.4';
  static const cipherAll = 'ALL:!COMPLEMENTOFDEFAULT:!eNULL';
  static const cipherEcdsa =
      'ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384';
  static const domainId = '102286';
  static const domainName = '102286.cloud.justalk.com';
  static const sipGatewayRpc = 'updateStatus.SipGatewayPub.SipGateway';
  static const authnamePrefix = 'CMIJEGOM';
  static const channelId = 'kcc';
  static const deleteIntCode = '1';
  static const sipFlag = '4';
  static const coreNetwork = 'Cf_WuYouXing';
  static const audioCodec = 'PCMA';

  static String userUri(String e164) => '[username:$e164@$domainName]';
}

# Rindt 客户端

Rindt 的 Flutter 客户端。使用说明见 [iOS](../docs/ios.md) 和 [Android](../docs/android.md)。

## 平台

| 平台 | 标识 | 说明 |
| --- | --- | --- |
| Android | `pm.sox.rin` | 仅支持 arm64-v8a。语音桥使用无忧行官方 Android 版的原生库 `libmtc.so` 和 `libzmf.so`，只向 Flutter 提供 Router 登录、TLS 证书固定、SipGateway 注册和会话管理。 |
| iOS | `eu.badasstemple.juice`（Nekoko LLC） | 需要 iOS 16 或更新版本。直连语音引擎来自 `justcall/cmd/monitor` 的 Go 代码，Xcode 构建时由 `ios/scripts/build_voice.sh` 编译为静态库。`ios/Runner` 中的原生代码负责 CallKit、PushKit、通知和 Jochen 连接。通过 TestFlight 分发。 |

语音信令使用 Router 的私有 TLS 协议，不使用 SIP REGISTER。

## 开发

需要 Flutter 3.44.2。构建 iOS 还需要 Xcode 和 Go 1.26 或更新版本。

```sh
flutter pub get
flutter gen-l10n
flutter analyze
flutter test
flutter build apk --debug --target-platform android-arm64
```

iOS 原生测试使用模拟器，无需签名：

```sh
xcodebuild test -workspace ios/Runner.xcworkspace -scheme Runner \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' CODE_SIGNING_ALLOWED=NO
```

模拟器取不到推送令牌，后台来电、锁屏接听和推送送达需要在真机上验证。

## 代码结构

| 路径 | 内容 |
| --- | --- |
| `lib/app_state.dart` | 应用状态：账户、号码托管、短信和通话 |
| `lib/ui/` | 界面 |
| `lib/api/` | 无忧行 HTTP 接口 |
| `lib/voice/` | 通话：原生语音桥接口、iOS 的 Jochen 连接、录音 |
| `lib/session/vault.dart` | 本地账户和历史记录 |
| `lib/l10n/` | 中文和英文文案（`app_zh.arb`、`app_en.arb`） |
| `ios/Runner/VoiceBridge.swift` | CallKit、PushKit 和通话状态 |
| `ios/Runner/JochenClient.swift` | Jochen 设备注册和 WebSocket 连接 |
| `ios/Runner/VoiceAudio.swift` | 音频会话和听筒、扬声器切换 |
| `android/app/src/main/kotlin/pm/sox/rin/` | Android 原生桥、短信服务和来电通知 |
| `test/` | Flutter 测试 |

## 图标与发布

- iOS 图标、构建和 TestFlight 上传：[iOS 构建与 TestFlight](docs/testflight.md)
- Android APK 和 Jochen 发布：[发布流程](../RELEASING.md)

# Rindt

[English](README.en.md)

Rindt 是中国移动「无忧行」号码的第三方 iOS 和 Android 客户端。Jochen 是配套的自建服务器，全天在线监听这些号码，把短信和来电转到 Telegram、Bark 或 iPhone。

本项目为非官方项目，与中国移动、无忧行和 Juphoon 均无关联。

## 功能

Rindt App：

- 登录多个号码并随时切换，短信、通话记录按号码分开
- 网络通话：拨打和接听，静音、免提、拨号键盘、通话录音
- 号码托管：把号码的来电和短信转到本机
- iOS 连接 Jochen 后，锁屏时来电通过系统来电界面（CallKit）响铃，新短信以通知推送
- 简体中文和 English，浅色和暗色外观

Jochen 服务器：

- 同时监听多个号码，断线后自动重连
- 短信通知：Telegram 机器人、Telegram 用户、Bark、iOS 推送
- 来电转为 Telegram 私聊通话，或在 iPhone 上响铃；每个号码可以单独设置
- 无人接听时自动录音，录音由 Telegram 机器人发送
- 中文管理网页：通知规则、账户、短信查看、iOS 设备关联、Telegram 登录
- 内置 Rindt 的 Apple 推送身份，自建服务器不需要 Apple 开发者账号就能推送到 iPhone

## 工作方式

```mermaid
flowchart LR
    W["无忧行服务"]
    J["Jochen 服务器"]
    T["Telegram"]
    B["Bark"]
    A["Apple 推送服务"]
    I["iPhone 上的 Rindt"]
    D["Android 上的 Rindt"]
    W <--> J
    J --> T
    J --> B
    J --> A
    A --> I
    I <-->|HTTPS 与 WebSocket| J
    W <-->|手机直连| I
    W <--> D
```

Rindt 可以单独使用，直接连接无忧行服务。需要 Telegram 或 Bark 通知，或者需要 iPhone 在后台接听来电时，再部署 Jochen。

## 开始使用

| 想要 | 需要 | 文档 |
| --- | --- | --- |
| 在 Android 手机上使用号码 | Rindt Android | [Android 使用说明](docs/android.md) |
| 在 iPhone 上使用号码，后台接听来电、收短信通知 | Rindt iOS 和 Jochen | [iOS：CallKit 来电与推送通知](docs/ios.md) |
| 把短信和来电转到 Telegram 或 Bark | Jochen | [Jochen 部署与配置](justcall/README.md) |

## 下载

- Android APK（arm64-v8a）和 Jochen Linux 版（x64、arm64）在 [GitHub Releases](https://github.com/iebb/Rindt/releases)，每个文件都附有 SHA-256 校验文件。目前的 v1.0.1 发布包还不支持 iOS 接入；需要 iOS 推送时，请从源码构建 Jochen。
- iOS 版通过 TestFlight 分发。先在 iPhone 上安装 TestFlight，再打开邀请链接。Apple 的页面会显示「juice.」。[加入 iOS 公测](https://testflight.apple.com/join/cdtZvpQr)

## 文档

- [iOS：CallKit 来电与推送通知](docs/ios.md)
- [Android 使用说明](docs/android.md)
- [Jochen 部署与配置](justcall/README.md)
- [推送证书说明](justcall/certs/apns/README.md)
- [Rindt 开发说明](rinkx/README.md)
- [发布流程](RELEASING.md)
- 技术细节（英文）：[通话桥接](justcall/docs/call-bridge.md)、[通话续期](justcall/docs/call-keepalive.md)、[账户保活与恢复](justcall/docs/account-keepalive.md)

## 仓库结构

| 目录 | 内容 |
| --- | --- |
| `rinkx/` | Rindt Flutter 客户端，包括 iOS 原生通话桥（CallKit、PushKit）和 Android 原生语音桥 |
| `justcall/` | Jochen：Python 服务（管理网页、Telegram、推送）和 Go 监听程序 |
| `docs/` | 使用说明 |
| `.github/workflows/` | CI 和发布流程 |

开发、测试和构建命令见 [Rindt 开发说明](rinkx/README.md) 和 [Jochen 文档的开发部分](justcall/README.md)。向 `master` 推送和每个拉取请求都会运行 CI：Jochen 的 Python 与 Go 测试、Rindt 的 Flutter 测试和 Android 构建，以及 iOS 原生测试。

## 许可

Rindt 和 Jochen 的项目源码采用 GNU Affero General Public License v3.0（`AGPL-3.0-only`）。第三方组件适用各自的条款。[许可证](LICENSE) · [第三方组件说明](THIRD_PARTY_NOTICES.md)

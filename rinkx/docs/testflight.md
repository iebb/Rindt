# iOS 构建与 TestFlight

当前 iOS 构建对应 Nekoko LLC（Team ID `NG3BPUMQ4N`）的 `eu.badasstemple.juice`，通过 TestFlight 分发。Apple 的邀请页显示为「juice.」。[加入 iOS 公测](https://testflight.apple.com/join/cdtZvpQr)

## 图标

源文件为 `assets/branding/orange-half-3d.png`，使用 imagegen 生成圆润的 3D 切半橙子，提示词见 `assets/branding/orange-half-3d.prompt.txt`。安装 ImageMagick 后，在 `rinkx/` 运行：

```sh
python3 scripts/render_icons.py
```

脚本从同一张原图生成 iOS、Android 和 macOS 所需尺寸；iOS 的 1024 像素图标不带透明通道。原来的 SVG 留作设计参考。

## 构建与上传

需要 Flutter、Xcode、Go，以及 Nekoko LLC 的 Apple Distribution 签名身份。Go 音频引擎由 Xcode 的 `ios/scripts/build_voice.sh` 构建，不使用 Android 原生 SDK。

1. 运行 `flutter pub get`、`flutter analyze` 和 `flutter test`。
2. 在 Xcode 中打开 `ios/Runner.xcworkspace`，选择 Runner、Nekoko LLC 和 Release 配置。
3. 使用带有 production `aps-environment` 的 App Store Connect provisioning profile 归档。
4. 导出 App Store Connect IPA，上传 TestFlight，等待 Apple 的构建处理完成。

TestFlight 构建在上传 90 天后过期，过期前需要上传新构建。

签名证书私钥、provisioning profile 和上传 API key 保存在本机或 CI 密钥存储中。不要放进 Git，也不要使用共享 APNs 证书给 App 签名。

## 推送

App 启用了推送通知和后台模式（`audio`、`voip`、`remote-notification`）。`aps-environment` 由构建设置 `APS_ENVIRONMENT` 决定：Debug 为 sandbox（`development`），Release 和 TestFlight 为 `production`。来电使用 PushKit 和 CallKit，短信使用普通通知；Jochen 按设备注册时上报的环境选择 Apple 端点。

iOS 安装包不包含推送私钥。Jochen 内置 `eu.badasstemple.juice` 的推送身份；更换 Bundle ID 后，需要在 Jochen 中配置自己的证书或 `.p8` 密钥，见 [推送证书说明](../../justcall/certs/apns/README.md)。设备关联和排查见 [iOS 使用说明](../../docs/ios.md)。

模拟器取不到推送令牌。后台来电、听筒与扬声器切换和推送送达需要在真机上验证。

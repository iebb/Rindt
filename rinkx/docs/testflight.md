# iOS TestFlight

当前 iOS 构建对应 Nekoko LLC（Team ID `NG3BPUMQ4N`）的 `eu.badasstemple.juice`，仅分发到 TestFlight。Android 包名仍是 `pm.sox.rin`。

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

签名证书私钥、provisioning profile 和上传 API key 保存在本机或 CI 密钥存储中。不要放进 Git，也不要使用共享 APNs 证书给 App 签名。

## 推送

Rindt 在「Jochen 服务器」中填写 HTTPS 地址后，点击「获取设备令牌」。每个服务器使用独立的随机设备令牌，并先存入 iOS Keychain；重试注册会沿用同一令牌。复制令牌到服务器网页的「iOS 接入」页，关联需要使用的号码，再回到 App 连接。服务器只保存令牌哈希，注册成功本身不会授予账户或短信访问权限。

每台手机的设备令牌与 APNs / PushKit 令牌分开管理；Apple 令牌更新时会刷新注册。网页可撤销单台设备，而无需更新其他手机。旧服务器的共享接入令牌仍可兼容，新部署不需要共享接入令牌。

Debug 构建注册 sandbox 推送令牌，Release / TestFlight 注册 production 令牌。来电使用 PushKit / CallKit，短信使用普通通知。服务端按设备注册的环境选择 Apple 端点。

自建推送见 [Jochen 证书说明](../../justcall/certs/apns/README.md)。公开分发推送身份时只能使用单应用专用证书；iOS 安装包不包含该私钥。

模拟器构建与测试不能替代真机上的后台来电、扬声器/听筒切换和推送验证。

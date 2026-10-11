# juice 推送证书

`juice.pem` 是供自建 Jochen 使用的应用专用 APNs TLS 身份，包含证书和配套私钥。该身份可由项目维护者签发并公开分发，仅用于 `eu.badasstemple.juice` 及该应用的 VoIP 推送，不是 Apple 开发者账号或 App Store Connect 管理密钥。

服务器直接通过 HTTP/2 连接 Apple；无需把设备令牌发送给公共中转服务。设备在连接自己的 Jochen 时注册普通通知和 VoIP 令牌，TestFlight 使用 production 环境。

## 使用

将匹配此 App ID 的证书及私钥保存为 `certs/apns/juice.pem`；发布包带有该文件时直接保留。首次安装默认关闭推送，安装证书后在网页“iOS 接入”中启用推送。Bundle ID 使用 `eu.badasstemple.juice`。在 App 中填写自己的 Jochen HTTPS 地址、获取设备令牌并在网页关联号码，允许系统通知，并为需要接听的号码选择 iOS 来电路由。

配置文件对应：

```toml
[apns]
enabled = true
authentication = "certificate"
certificate_path = "certs/apns/juice.pem"
bundle_id = "eu.badasstemple.juice"
```

证书与私钥本身有意公开，但设备令牌、Jochen 接入令牌、账户凭据仍须保密。知道共享证书和设备推送令牌的人可以向该设备发送此应用的通知。

## 更新与自定义应用

维护者须在证书到期前为同一 App ID 续签并发布新版 `juice.pem`；用户替换该文件后重启 Jochen。服务器会拒绝过期、应用不匹配或私钥不匹配的证书。

自行修改 Bundle ID 后，需要配置自己的证书，或使用原有 token 方式：

```toml
[apns]
enabled = true
authentication = "token"
team_id = "YOUR_TEAM_ID"
key_id = "YOUR_APNS_KEY_ID"
key_path = "certs/apns/AuthKey.p8"
bundle_id = "your.custom.app"
```

`auto` 模式下，已填写 Team ID 或 Key ID 时使用 token，否则使用证书。旧版未指定 Bundle ID 的 token 配置保留 `pm.sox.rin`，避免升级改变推送目标。自定义 `.p8`、发布签名私钥和 App Store Connect 管理密钥不进入仓库。

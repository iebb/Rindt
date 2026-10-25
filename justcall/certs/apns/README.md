# juice 推送证书

`juice.pem` 是供自建 Jochen 使用的应用专用 APNs TLS 身份，包含证书和配套私钥。该身份按项目维护者的要求公开分发，并内置到服务端，仅用于 `eu.badasstemple.juice` 及该应用的 VoIP 推送，不是 Apple 开发者账号或 App Store Connect 管理密钥。

当前身份由 Nekoko LLC 为 `eu.badasstemple.juice` 签发，有效期至 2027-11-24 03:56 UTC。证书 SHA-256：`49169f10e19aa05bf77b0e4bb95372b9945ca6cf00a9e04389bed4e196e922e9`。

服务器直接通过 HTTP/2 连接 Apple；无需把设备令牌发送给公共中转服务。设备在连接自己的 Jochen 时注册普通通知和 VoIP 令牌，TestFlight 使用 production 环境。

## 使用

Jochen 服务端和打包后的可执行文件已内置此推送身份，默认不需要额外证书文件。发布包也提供 `certs/apns/juice.pem`，可供其他推送程序使用。在网页“iOS 接入”中启用接入和推送。Bundle ID 使用 `eu.badasstemple.juice`。在 App 中填写自己的 Jochen HTTPS 地址、获取设备令牌并在网页关联号码，允许系统通知，并为需要接听的号码选择 iOS 来电路由。

配置文件对应：

```toml
[apns]
enabled = true
authentication = "certificate"
certificate_path = "" # 留空使用服务端内置身份；填写路径可覆盖。
bundle_id = "eu.badasstemple.juice"
```

证书与私钥本身有意公开，但设备令牌、Jochen 接入令牌、账户凭据仍须保密。知道共享证书和设备推送令牌的人可以向该设备发送此应用的通知。

## 更新与自定义应用

维护者须在证书到期前为同一 App ID 续签，更新 `juice.pem`，运行以下命令并重新发布服务端：

```sh
python scripts/embed-apns.py
```

该脚本校验证书期限、应用与私钥，再生成 `justcall/builtin_apns.py`。使用内置身份的用户更新可执行文件；使用 `certificate_path` 覆盖的用户替换该文件后重启 Jochen。服务器会拒绝过期、应用不匹配或私钥不匹配的证书。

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

# Rindt iOS：CallKit 来电与推送通知

Rindt iOS 可以单独使用，也可以连接自建的 [Jochen 服务器](../justcall/README.md)。单独使用（「手机直连」）时，Rindt 只在打开期间收发短信和通话。连接 Jochen 后，服务器全天在线监听号码；iPhone 锁屏或 Rindt 没有运行时，新短信以通知推送，来电通过系统来电界面（CallKit）响铃。

## 安装

- 需要 iOS 16 或更新版本。
- 先在 iPhone 上安装 TestFlight，再打开邀请链接并安装「juice.」测试版（Bundle ID `eu.badasstemple.juice`）。[加入 iOS 公测](https://testflight.apple.com/join/cdtZvpQr)
- 自行构建见 [iOS 构建与 TestFlight](../rinkx/docs/testflight.md)。更换 Bundle ID 后，内置推送身份不再适用，需要在 Jochen 中配置自己的推送证书或密钥，见 [推送证书说明](../justcall/certs/apns/README.md)。

## 登录与号码托管

用手机号和短信验证码（或密码）登录。号码已经导入 Jochen 时，可以在登录页选择「使用 Jochen 登录」，号码从服务器载入，无需再次验证。

iOS 不允许 App 修改蜂窝网络设置。开启「号码托管」时，Rindt 会提示手动开启数据漫游：

1. 打开 iPhone 的「设置」>「蜂窝网络」。
2. 选择托管号码所在的 SIM 卡，开启「数据漫游」。
3. 返回 Rindt，点「我已开启」。

确认之后 Rindt 才提交托管请求。Android 版的自动验证流程不用于 iOS。

## 工作方式

```mermaid
sequenceDiagram
    participant C as 来电方
    participant J as Jochen
    participant A as Apple 推送服务
    participant R as iPhone 上的 Rindt
    C->>J: 拨打号码
    J->>R: 来电事件（Rindt 在线时经 WebSocket）
    J->>A: 1 秒内未收到确认时发送 VoIP 推送
    A->>R: PushKit 唤醒 Rindt
    R->>R: CallKit 显示来电
    R->>J: 接听
    J-->>R: 通话语音由服务器转接
```

- 短信：Jochen 把新短信实时发给已连接的 Rindt。Rindt 未连接或 1 秒内没有确认时，Jochen 通过 Apple 推送服务发送普通通知，标题是发件人，正文是短信内容（最多 350 字）。
- 来电：只有号码的来电接听方式为「iOS Rindt」，并且这台 iPhone 为该号码开启了「本机接听」时，Jochen 才发送 VoIP 推送。Rindt 收到推送后立即在 CallKit 中显示来电，锁屏时也会响铃。
- 多台 iPhone：同一号码关联多台 iPhone 时会同时响铃，最先接听的设备处理这通电话；正在通话的 iPhone 会跳过新来电。所有 iPhone 都忙且 Jochen 开启了无人接听录音时，这通来电改为录音，由 Telegram 机器人发送。
- 语音：经 Jochen 接听的来电，语音由服务器转接，通话界面显示「服务器转接」。
- 外呼：Rindt 拨号时先接管这个号码，由手机负责连接、信令和语音（「本机语音」）。也可以在拨号页先点「接管通话」，准备好后两分钟内可以直接拨号；通话期间不计时，挂断后重新保留两分钟。空闲时退到后台会自动归还号码；手机失联后，Jochen 连续三分钟没有收到通话活动，会先验证登录状态，再恢复服务器接听。

## 连接 Jochen

开始前，Jochen 需要可以通过 HTTPS 访问，见服务器文档的「iOS 接入与 HTTPS」。GitHub Releases 中的 v1.0.1 还不支持 iOS 接入，请使用当前 `master` 构建的 Jochen。

在 Jochen 管理网页：

1. 打开「iOS 接入」，勾选「允许 iOS Rindt 连接」和「启用 iOS 推送（短信、来电）」，保存。
2. 在「设置」的「默认来电接听方式」中选择「iOS Rindt 接听」；也可以在「账户」页为单个号码设置「来电接听方式」。

在 Rindt：

3. 打开「Jochen 服务器」（登录页的「使用 Jochen 登录」，或账号页中的入口），填写服务器地址，例如 `https://jochen.example.com`，点「获取设备令牌」，再点「复制设备令牌」。
4. 回到网页「iOS 接入」，把令牌粘贴到「App 的设备令牌」，勾选允许这台 iPhone 使用的号码，点「关联设备与号码」。
5. 回到 Rindt 连接。按提示允许通知，并保持「系统来电（CallKit）」开启。
6. 服务器上的号码会出现在「服务器账户」中。手机上已登录、服务器上还没有的号码，点「上传账户并连接」上传；已连接后用「同步到 Jochen」。
7. 在「通话设置」的「本机接听」中，选择这台 iPhone 为哪些号码响铃。

服务器上还没有号码时，第 4 步可以不勾选号码，连接后再从 Rindt 上传。上传的新号码会自动关联到这台 iPhone；服务器上已有、但没有授权给这台 iPhone 的号码不会被覆盖。

每台 iPhone 对每个服务器生成独立的设备令牌，保存在 iOS 钥匙串中；服务器只保存令牌的哈希。设备令牌只用于连接 Jochen，Apple 的推送令牌由 Rindt 自动注册和更新，无需手动填写。管理员关联之前，服务器拒绝该设备读取账户、短信或通话。

连接后，「Jochen 服务器」页会显示服务器连接、通知权限，以及推送服务和后台来电是否可用。

## 管理设备

- 网页「iOS 接入」列出等待关联和已关联的 iPhone，以及每台设备的号码、连接状态和推送注册状态。
- 重新粘贴同一设备令牌可以调整号码范围。
- 「撤销」使该设备令牌立即失效并断开连接，其他 iPhone 不受影响。设备正在通话或接管号码时，需要先结束通话并恢复服务器接听。
- Rindt 中的「退出 Jochen」只移除手机上的服务器配置，服务器上的账户会保留。退出或被撤销后重新连接，需要再次关联。

## Jochen 不可用时

- 在 Rindt 前台点「本地接管」，由手机直接处理该号码。Jochen 恢复后点「恢复服务器接听」归还号码。
- 号码登录失效，或号码在其他地方登录时，自动连接会暂停。在 Rindt 重新登录该号码并同步到 Jochen；确认另一端已经停止使用后，也可以直接恢复服务器接听。

## 关闭 CallKit

部分地区无法使用 CallKit。关闭「系统来电（CallKit）」后，Rindt 不再注册 VoIP 推送，后台和锁屏时来电不会响铃；Rindt 在前台并连接 Jochen 时，来电显示在应用内的通话界面。短信通知不受影响。

## 推送身份与隐私

- Jochen 内置 `eu.badasstemple.juice` 的 APNs 证书和私钥。该推送身份按维护者的决定公开，自建服务器直接连接 Apple 推送服务，不需要 Apple 开发者账号，也不经过第三方中转。证书有效期至 2027-11-24，详见 [推送证书说明](../justcall/certs/apns/README.md)。
- Debug 构建注册 sandbox 推送环境，TestFlight 构建注册 production 环境；Jochen 按设备注册时上报的环境选择 Apple 端点。
- 短信通知的发件人和正文会经过 Apple 推送服务。来电推送包含本机号码、来电号码和通话标识。
- 推送身份公开意味着，任何人只要知道某台设备的推送令牌，就能向它发送 Rindt 通知。请保护好推送令牌、Jochen 设备令牌和账户凭据。

## 排查

| 现象 | 处理 |
| --- | --- |
| 「通知权限」显示未开启 | 点「去设置」，在 iOS 设置中允许 Rindt 发送通知。 |
| 「推送服务」显示暂不可用 | iPhone 没有取得 Apple 推送令牌。模拟器取不到令牌；请使用 TestFlight 或已签名的真机构建，确认网络可以访问 Apple，然后重新打开 Rindt。 |
| 「后台来电」显示暂不可用 | CallKit 没有显示来电。所在地区可能无法使用 CallKit，可以关闭「系统来电（CallKit）」，改为在前台接听。 |
| 前台能接听，后台不响铃 | 依次确认：号码的来电接听方式为「iOS Rindt」；Rindt 开启了「系统来电（CallKit）」；「本机接听」包含该号码；网页「iOS 接入」中这台设备的来电推送已注册。 |
| 收不到任何推送 | 确认网页「iOS 接入」启用了推送，并在服务器上用 `journalctl -u jochen` 查看 APNs 错误。Apple 返回 `BadDeviceToken` 或 `Unregistered` 时，Jochen 会清除该令牌；重新打开 Rindt 即可重新注册。 |
| 网页显示手机离线 | Rindt 进入后台后会断开实时连接，这是正常现象。推送注册状态单独显示，离线不影响推送。 |
| 手机退出后仍显示接管中 | 外呼接管在手机失联三分钟后自动恢复。仍未恢复时，确认手机已经结束通话，再点网页「账户」页的「恢复服务器接听」。 |
| 通话有杂音、无声或断线 | 在 Rindt「通话诊断」中开启诊断，复现一次后关闭，再「导出诊断」。服务器端可开启 `[jochen] verbose = true` 记录信令时序。 |

后台来电、锁屏接听、听筒与扬声器切换和推送送达都需要在真机上验证，模拟器无法代替。

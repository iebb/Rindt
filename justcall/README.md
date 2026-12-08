# Jochen

Jochen 是 Rindt 的自建服务器。它同时监听多个无忧行号码，按设置把短信和来电转到 Telegram、Bark 和 iPhone 上的 Rindt，并提供密码保护的中文管理网页。[Rindt 项目首页](https://github.com/iebb/Rindt)

## 运行要求

- Linux x86-64 或 arm64，使用 systemd。
- 号码来自 Rindt 导出的账户；Jochen 本身不做短信验证码登录。
- 发布包不需要安装 Python。从源码运行需要 Python 3.11 或更新版本，以及 `go.mod` 指定的 Go 版本。
- 按需准备：Telegram API 凭据和机器人、Bark、供 iPhone 连接的域名和 HTTPS 证书。

## 安装

### 发布包

从 [GitHub Releases](https://github.com/iebb/Rindt/releases) 下载与服务器架构对应的 `jochen-<版本>-linux-x64.tar.gz` 或 `jochen-<版本>-linux-arm64.tar.gz`，校验后解压：

```sh
sha256sum -c jochen-<版本>-linux-x64.tar.gz.sha256
sudo mkdir -p /opt/jochen
sudo tar -xzf jochen-<版本>-linux-x64.tar.gz -C /opt/jochen --strip-components=1
cd /opt/jochen
sudo cp config.example.toml config.toml
sudo chmod 600 config.toml
sudo ./jochen --config config.toml install
```

发布包包含 `jochen`、`bin/jochen-monitor`、配置样例和 `certs/`。iOS 接入需要 Jochen 1.0.27 或更新版本。

### 从源码运行

```sh
git clone https://github.com/iebb/Rindt.git
cd Rindt/justcall
python3 -m venv .venv
.venv/bin/pip install .
go build -o bin/jochen-monitor ./cmd/monitor
cp config.example.toml config.toml
chmod 600 config.toml
sudo .venv/bin/jochen --config config.toml install
```

在与服务器架构相同的 Linux 上运行 `scripts/build-linux.sh`，可以生成与发布包相同的单文件程序 `dist/jochen`（需要先安装 PyInstaller）。

## 首次启动

`install` 会创建并启动 systemd 服务 `jochen`。配置不完整时管理网页照常启动，并显示需要修正的项目。

`[web] password` 为空时，Jochen 首次启动会生成随机密码，写回 `config.toml`（权限 `0600`），日志中不会出现密码。

管理网页默认只监听 `127.0.0.1:8080`。服务器在远端时，先建立 SSH 转发，再在本机浏览器打开 `http://127.0.0.1:8080`：

```sh
ssh -L 8080:127.0.0.1:8080 your-server
```

如果改为监听局域网或公网地址，请把网页放在 HTTPS 反向代理之后。

## 导入号码

- 在 Rindt「账号」页点「导出」，把剪贴板中的 JSON 粘贴到网页「账户」页导入。「合并并更新」保留其他号码；「替换全部账户」只保留本次导入的号码。
- iPhone 上的 Rindt 连接 Jochen 后，可以直接上传号码。[iOS 使用说明](https://github.com/iebb/Rindt/blob/master/docs/ios.md)

账户保存在 `.local/accounts.json`。号码登录失效时，在 Rindt 重新登录，再导出或同步一次。

## 管理网页

| 页面 | 内容 |
| --- | --- |
| 设置 | 通知规则；Telegram 机器人、Telegram 用户和 Bark；网页密码 |
| 账户 | 号码列表、改名、导入、删除；每个号码的「来电接听方式」；「恢复服务器接听」 |
| 短信 | 最近 200 条短信，可以按号码筛选，或搜索发件人和内容 |
| iOS 接入 | 允许 Rindt 连接、启用推送、关联和撤销 iPhone |
| 帮助 | 网页与 Rindt 的使用说明 |

号码显示为 `138 0000 0000` 格式，不显示 `+86`。登录令牌、SIP 凭据和设备标识不会出现在网页上；机器人令牌、Bark 设备密钥和网页密码保存后不再显示，留空表示保持原值。

保存设置时，Jochen 按启动时的规则校验，然后替换 `config.toml`（保持 `0600`）并自动重载，无需重启服务。网页登录 12 小时后过期。

## 通知与来电

「设置」页的通知规则：

- 收到短信时通知：Telegram 机器人、Telegram 用户、Bark，可以多选。已关联的 iPhone 总会收到短信推送。
- 默认来电接听方式：不转接来电、Telegram 接听或 iOS Rindt 接听。每个号码可以在「账户」页单独设置，「沿用默认」表示使用这里的选择。
- 收到来电时通知：Bark，可以与接听方式同时使用。
- 无人接听录音：Telegram 通话在设定秒数内无人接听时，Jochen 接起来电并录音，录音以 WAV 文件由 Telegram 机器人发送。接听方式为「不转接来电」的号码同样在等待后录音；iOS 来电在所有 iPhone 都忙时改为录音。

Telegram 同一时间只处理一通电话。

### Telegram

Telegram 功能需要以下全部配置，缺少任何一项时 Telegram 部分都不会启动：

- 在 [my.telegram.org](https://my.telegram.org) 申请的 API ID 和 API Hash。
- 机器人令牌，向 @BotFather 申请。
- 用于发起通话的 Telegram 用户账号。在「设置」中保存上面的信息后，点「登录 Telegram 用户」，在网页中依次输入手机号、验证码和两步验证密码（如有）；也可以在服务器上运行 `jochen --config config.toml login`。手机号、验证码和密码不会写入配置或日志。
- 「目标用户 ID」：接听转接电话的另一个 Telegram 账号，它必须能接到上面这个账号的来电。
- 「允许使用机器人的用户 ID」：接收机器人短信通知并可以使用命令的用户，留空时为目标用户。

机器人命令：

| 命令 | 说明 |
| --- | --- |
| `/status` | 查看各号码状态 |
| `/messages <号码或序号> [条数]` | 查看某个号码最近的短信，最多 20 条 |
| `/dial [号码]` | Jochen 先呼叫你的 Telegram，接通后用所选号码拨打目标号码。号码使用 E.164 格式，例如 `+442071234567`。只有目标用户可以使用，且只能选择接听方式为 Telegram 的号码 |
| `/help` | 显示菜单 |

### Bark

把 Bark App 中的设备密钥填入「Bark」。默认服务器是 `https://api.day.app`，也可以改为自建的 Bark 服务器。可以设置分组、提示音和通知级别（普通、时效性、静默、重要警告）；来电提醒可以持续响铃 30 秒。「发送测试通知」使用表单中的当前值，不会保存。Bark 发送失败只记录日志，不影响 Telegram 和通话。

## iOS 接入与 HTTPS

iPhone 通过 HTTPS 连接 Jochen 的 `/api/mobile/`（包括 WebSocket）。管理网页保持监听 `127.0.0.1`，由反向代理只公开 `/api/mobile/` 和 `/healthz`：

- [deploy/apache-mobile.conf.example](deploy/apache-mobile.conf.example) 是 Apache 2.4.47 或更新版本的示例，需要 `ssl`、`proxy`、`proxy_http`、`headers` 和 `rewrite` 模块，已包含 WebSocket 转发、Let's Encrypt 验证路径和管理页面拦截。
- 使用其他反向代理时，同样只转发这两个路径，并先清除客户端传入的 `X-Forwarded-For`，再写入单个真实客户端 IP。Jochen 只采信来自本机代理的单个 IP，用它限制每个 IP 每小时最多注册 10 台新设备。

推送默认使用内置的 Rindt 推送身份：

```toml
[mobile]
enabled = true
devices = ".local/mobile-devices.json"

[apns]
enabled = true
certificate_path = "" # 留空使用内置推送身份
bundle_id = "eu.badasstemple.juice"
```

这两项也可以在网页「iOS 接入」中开启。`mobile.api_token` 只用于兼容旧版客户端，新部署留空。[iOS 设备关联与排查](https://github.com/iebb/Rindt/blob/master/docs/ios.md) · [推送证书与自定义 App](certs/apns/README.md)

启用 iOS 接入后，可以这样检查反向代理，正常情况下依次返回 `{"status": "ok"}`、401 和 403：

```sh
curl https://jochen.example.com/healthz
curl -i https://jochen.example.com/api/mobile/bootstrap
curl -i https://jochen.example.com/login
```

## 配置文件

[config.example.toml](config.example.toml) 列出了全部选项，大部分可以在网页修改。以下选项只能在文件中修改：

| 选项 | 说明 |
| --- | --- |
| `[telegram] session` | Telegram 会话文件位置，默认 `.local/telegram` |
| `[jochen] accounts` | 账户文件，默认 `.local/accounts.json` |
| `[jochen] monitor`、`ca` | 监听程序和 Juphoon 根证书的路径 |
| `[jochen] verbose` | 记录通话信令时序，用于排查 |
| `[jochen] keepalive_interval_seconds`、`keepalive_timeout_seconds` | 号码心跳间隔和超时，默认 30 秒和 15 秒 |
| `[web] host`、`port` | 管理网页的监听地址，默认 `127.0.0.1:8080` |
| `[mobile] devices` | iOS 设备注册文件 |
| `[apns]` 的其他选项 | 自定义推送证书或 `.p8` 密钥 |

## 服务管理

```sh
sudo ./jochen --config config.toml install     # 安装并启动
./jochen --config config.toml status
sudo ./jochen --config config.toml uninstall
journalctl -u jochen -f
```

从源码安装时，把 `./jochen` 换成 `.venv/bin/jochen`。服务意外退出时，systemd 会在 5 秒后重启它；启用管理网页时（默认启用），监听程序意外退出后也会在 5 秒后自动重启。

## 数据、升级与备份

`.local/` 保存 Telegram 会话、账户、iOS 设备注册和短信数据库 `events.sqlite3`。升级前备份 `config.toml` 和 `.local/`，然后停止服务，替换 `jochen` 和 `bin/jochen-monitor`，再启动。

短信投递在独立任务中进行。发送失败的短信保留在数据库中，每 30 秒重试一次；每个接收者的投递结果单独记录，重启后不会重复发送已经送达的消息。

## 保活与排查

每个号码每 30 秒发送一次只读心跳，15 秒内没有响应就重新连接，并在重连前刷新登录凭据。通话中另有每 30 秒一次的通话续期。

排查通话问题时，设置 `[jochen] verbose = true`，或在服务环境中设置 `JOCHEN_VERBOSE=1`。日志会记录信令时序和音频帧计数，不包含音频内容和凭据。不要为 Jochen 开启旧的 `ARCL_TRACE`，它可能记录数据包内容。

检查空闲连接是否正常时，在服务环境中设置 `JOCHEN_PROBE_AFTER=10s`。每个号码就绪 10 秒后，监听程序发送一次只读查询（`getRelations.User.User`），不会拨打电话，也不会发起 Telegram 通话。

技术细节（英文）：

- [通话桥接](docs/call-bridge.md)
- [通话续期](docs/call-keepalive.md)
- [账户保活与恢复](docs/account-keepalive.md)

## 开发

```sh
python3 -m venv .venv
.venv/bin/pip install . pytest
.venv/bin/python -m pytest -q
go test -race ./...
go vet ./...
```

| 路径 | 内容 |
| --- | --- |
| `justcall/daemon.py` | 主进程：启动监听程序、分发事件、重载配置 |
| `justcall/web.py` | 管理网页 |
| `justcall/mobile.py` | iOS 接口、WebSocket 和推送 |
| `justcall/telegram.py`、`justcall/bot.py` | Telegram 用户通话和机器人 |
| `justcall/notifications.py` | Bark |
| `justcall/apns.py`、`justcall/builtin_apns.py` | Apple 推送和内置推送身份 |
| `cmd/monitor/`、`arcl/` | Go 监听程序和无忧行协议实现 |
| `tests/` | Python 测试 |

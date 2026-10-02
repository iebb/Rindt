"""User-facing setup instructions, served by the authenticated admin UI."""


SETUP_GUIDE = """
<section class="page-intro"><h1>部署与构建</h1><p>在 Ubuntu 构建 Jochen，并连接 iOS Rindt。</p></section>
<div class="settings guide">
  <section class="card"><h2>Ubuntu 源码运行</h2>
    <p>先进入 Ubuntu 上的 <code>justcall</code> 目录。使用 uv 安装 Python 3.12，并准备 Go 1.26 或以上。</p>
    <pre><code>cd /你的路径/Rindt/justcall
sudo apt update
sudo apt install -y build-essential binutils pkg-config libffi-dev libssl-dev ca-certificates
uv --version
go version</code></pre>
    <p>如果没有 Go 或版本不足，按 <a href="https://go.dev/doc/install" target="_blank" rel="noreferrer">Go 官方安装说明</a>安装适合服务器 CPU 的版本，然后重新打开终端。</p>
    <pre><code>uv python install 3.12
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python . pytest pyinstaller
.venv/bin/python -m pytest -q
go test ./...
go vet ./...
mkdir -p bin .local
CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o bin/jochen-monitor ./cmd/monitor
test -f config.toml || cp config.example.toml config.toml
.venv/bin/jochen --config config.toml run</code></pre>
    <p>首次启动会为 <code>config.toml</code> 的 <code>[web]</code> 生成密码。打开 <code>http://127.0.0.1:8080</code>，使用该密码登录。配置尚未完成时，网页仍可访问。</p>
    <p>远程管理可先在自己的电脑运行 <code>ssh -L 8080:127.0.0.1:8080 用户名@服务器</code>，再访问本机的 8080 端口。手机正式接入需使用后文的 HTTPS 地址。</p>
    <p>在<a href="/">设置</a>选择通知与通话方式，在<a href="/mobile">iOS 接入</a>开启设备接入。已有账户可在手机选择「使用 Jochen 登录」；首次配置可在手机验证码登录后上传账户，也可在<a href="/accounts">账户</a>页手动导入。只使用 iOS 时，关闭 Telegram 通知并选择「iOS Rindt 通话」。</p>
    <p>前台运行检查完成后按 Ctrl+C 停止，再安装系统服务：</p>
    <pre><code>sudo .venv/bin/jochen --config config.toml install
.venv/bin/jochen --config config.toml status
journalctl -u jochen -f</code></pre>
  </section>
  <section class="card"><h2>PyInstaller 可执行文件</h2>
    <p>在上一步的同一虚拟环境和源码目录执行。构建脚本与 GitHub Release 使用相同参数，同时生成 Python 服务程序与 Go 监听程序。</p>
    <pre><code>JOCHEN_PYTHON=.venv/bin/python bash scripts/build-linux.sh</code></pre>
    <p>输出是 <code>dist/jochen</code> 和 <code>bin/jochen-monitor</code>。在此目录运行：</p>
    <pre><code>./dist/jochen --config config.toml run</code></pre>
    <p>部署时保留 <code>bin/</code>、<code>certs/</code>、<code>config.toml</code> 和运行数据 <code>.local/</code>。配置中的相对路径以 <code>config.toml</code> 所在目录为准。更新程序时保留现有配置与数据。</p>
    <p>需要将现有服务切换到 PyInstaller 版本时，先停止服务，再用新程序重写服务启动路径并启动：</p>
    <pre><code>sudo systemctl stop jochen
sudo ./dist/jochen --config config.toml install
sudo systemctl restart jochen
./dist/jochen --config config.toml status</code></pre>
    <p>在目标服务器相同架构的 Linux 上构建：x86-64 对应 amd64，ARM64 对应 arm64。PyInstaller 不能在 macOS 直接生成 Linux 程序；Linux 构建也不打包 glibc，建议在目标 Ubuntu 版本构建。参见 <a href="https://pyinstaller.org/en/stable/usage.html" target="_blank" rel="noreferrer">PyInstaller 官方说明</a>。</p>
  </section>
  <section class="card"><h2>iOS 编译与 TestFlight 归档</h2>
    <p>在 Mac 安装 Flutter 3.44.2 或兼容版本、Go 1.26 或以上及 Xcode。先在 Xcode → Settings → Locations → Command Line Tools 选择完整的 Xcode，避免工具仍指向独立 Command Line Tools，导致原生依赖找不到 iOS SDK。</p>
    <pre><code>cd /你的路径/Rindt/rinkx
flutter pub get
flutter build ios --release --no-codesign
open ios/Runner.xcworkspace</code></pre>
    <p>请打开 <code>rinkx/ios/Runner.xcworkspace</code>；其项目文件是同目录下的 <code>Runner.xcodeproj</code>。保留仓库的 <code>justcall</code> 目录，Xcode 会从中编译手机直连语音库。</p>
    <p>选择 Runner scheme，在 Signing &amp; Capabilities 中选择自己的 Team 和 App ID；将实际使用的 Bundle Identifier 填入<a href="/mobile">iOS 接入</a>页的「iOS 包名（Bundle ID）」并保存。包名可以自定义，必须与 Apple 开发者后台的 App ID 一致。工程已包含 Push Notifications、音频和 VoIP 后台模式，最低支持 iOS 16。</p>
    <p>选择 Any iOS Device，执行 Product → Archive，再在 Organizer 中 Validate App / Distribute App 上传到 App Store Connect。上传使用 App Store Connect 当前接受的 Xcode 版本，并在每次上传前递增 <code>pubspec.yaml</code> 的 build number。TestFlight 安装使用 production 推送环境，Debug 真机使用 sandbox。</p>
    <p>未提供 Apple 签名账号、推送凭据和真实通话账号时，只能验证编译、模拟器和本地协议流程。正式使用前还需在签名真机检查锁屏来电、双向音频和真实 APNs 投递。</p>
  </section>
  <section class="card"><h2>手机访问与通话检查</h2>
    <p>为服务器配置 HTTPS 域名，将请求反向代理到 <code>127.0.0.1:8080</code>。手机填写根地址，例如 <code>https://jochen.example.com</code>。保留 <code>Authorization</code> 请求头，并为 <code>/api/mobile/ws</code> 允许 WebSocket 升级和长连接。</p>
    <p>Nginx 的现有 HTTPS 站点可使用以下 location；TLS 证书与 server_name 沿用自己的域名配置：</p>
    <pre><code>location / {
    proxy_pass http://127.0.0.1:8080;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
}</code></pre>
    <p>服务器已有账户时，在手机选择「使用 Jochen 登录」，填写 HTTPS 地址和设备接入令牌。手机验证码登录后，可在「Jochen 服务器」上传账户。连接时允许通知权限，首次拨打或接听时允许麦克风权限。</p>
    <p>在<a href="/mobile">iOS 接入</a>页检查设备在线和对应号码，再检查短信、拨出、接听、挂断、扬声器和 DTMF。后台/锁屏来电需有效的 APNs 配置、CallKit 和已签名的 iPhone。</p>
    <p>普通通知注册与 VoIP 来电注册是两个状态；用户关闭系统通话界面时，应用保留前台通话和普通通知。Apple 要求 VoIP 来电推送报告给 CallKit，详见 <a href="https://developer.apple.com/documentation/pushkit/responding-to-voip-notifications-from-pushkit" target="_blank" rel="noreferrer">Apple PushKit 说明</a>。</p>
  </section>
</div>
"""

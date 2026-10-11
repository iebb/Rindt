import asyncio
import json
import pathlib
import re
import sqlite3
from types import SimpleNamespace

from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config
import justcall.web as web_module
from justcall.web import WebAdmin


def test_web_admin_requires_password_and_saves_valid_config(tmp_path) -> None:
    asyncio.run(_exercise_web_admin(tmp_path))


async def _exercise_web_admin(tmp_path) -> None:
    for name in ("monitor", "ca.pem"):
        (tmp_path / name).write_text("test", encoding="utf-8")
    (tmp_path / "accounts.json").write_text(
        json.dumps(
            {
                "app": "rindt",
                "accounts": [
                    {
                        "mobile": "13800000001",
                        "country_code": "86",
                        "label": "测试账户",
                        "avatar_url": "https://example.com/avatar.png",
                        "cs_forward": "2",
                        "http_token": "hidden-http-token",
                        "phone_login_token": "hidden-login-token",
                        "sip_password_enc": "hidden-sip-password",
                    }
                ],
            }
        ),
        encoding="utf-8",
    )
    config_path = tmp_path / "config.toml"
    config_path.write_text(
        """[telegram]
api_key = "secret-api-hash"
api_id = 123
bot_token = "secret-bot-token"
target_user_id = 456

[justcall]
accounts = "accounts.json"
monitor = "monitor"
ca = "ca.pem"

[web]
enabled = true
host = "127.0.0.1"
port = 8080
password = "initial-password"

[bark]
enabled = true
server_url = "https://api.day.app"
device_key = "hidden-bark-key"
group = "Jochen"
notify_sms = true
notify_calls = true
""",
        encoding="utf-8",
    )
    config = load_config(config_path)
    config.session.parent.mkdir(parents=True)
    connection = sqlite3.connect(config.session.parent / "events.sqlite3")
    connection.execute(
        """CREATE TABLE messages (
            event_id TEXT PRIMARY KEY, account_index INTEGER NOT NULL,
            account TEXT NOT NULL, sender TEXT NOT NULL, text TEXT NOT NULL,
            received_at TEXT DEFAULT CURRENT_TIMESTAMP)"""
    )
    connection.execute(
        "INSERT INTO messages(event_id, account_index, account, sender, text) VALUES (?, ?, ?, ?, ?)",
        ("message-1", 0, "+865550001", "+8613800000000", "测试短信内容"),
    )
    connection.commit()
    connection.close()
    saved = asyncio.Event()
    admin = WebAdmin(config, saved.set)
    client = TestClient(TestServer(admin.application()))
    await client.start_server()
    try:
        response = await client.get("/", allow_redirects=False)
        assert response.status == 302
        assert response.headers["Location"] == "/login"
        assert response.headers["Content-Security-Policy"].startswith("default-src 'none'")

        response = await client.get("/login")
        assert 'rel="icon" href="/favicon.svg"' in await response.text()
        assert "img-src 'self'" in response.headers["Content-Security-Policy"]

        response = await client.get("/favicon.svg", allow_redirects=False)
        assert response.status == 200
        assert response.content_type == "image/svg+xml"
        assert ">JC</text>" in await response.text()

        response = await client.post(
            "/login", data={"password": "wrong-password"}, allow_redirects=False
        )
        assert response.status == 401

        response = await client.post(
            "/login", data={"password": "initial-password"}, allow_redirects=False
        )
        assert response.status == 303

        response = await client.get("/")
        body = await response.text()
        assert response.status == 200
        assert '<html lang="zh-CN">' in body
        assert "设置" in body
        assert 'value="secret-api-hash"' in body
        assert "secret-bot-token" not in body
        assert "initial-password" not in body
        assert "hidden-bark-key" not in body
        assert "通知规则" in body
        assert "收到短信时通知" in body
        assert "收到来电时通知" in body
        assert "登录 Telegram 用户" in body
        assert "Telegram 会话路径" not in body
        assert "账户文件" not in body
        assert "监听程序" not in body
        assert "Router CA" not in body
        assert "监听地址" not in body
        assert "详细诊断" not in body
        csrf = re.search(r'name="csrf" value="([^"]+)"', body)
        assert csrf is not None

        response = await client.get("/accounts")
        accounts_body = await response.text()
        assert response.status == 200
        assert "账户管理" in accounts_body
        assert "138 0000 0001" in accounts_body
        assert '<p class="account-number">+8613800000001</p>' not in accounts_body
        assert 'data-live-account="+8613800000001"' in accounts_body
        assert 'src="https://example.com/avatar.png"' in accounts_body
        assert "已开启托管" in accounts_body
        assert "停泊" not in accounts_body
        assert "账户名称（可选）" in accounts_body
        assert "hidden-http-token" not in accounts_body
        assert "hidden-login-token" not in accounts_body
        assert "hidden-sip-password" not in accounts_body

        response = await client.post(
            "/accounts/update",
            data={
                "csrf": csrf.group(1),
                "index": "0",
                "label": "新名称",
                "action": "update",
            },
        )
        assert response.status == 200
        assert json.loads((tmp_path / "accounts.json").read_text())["accounts"][0]["label"] == "新名称"

        response = await client.post(
            "/accounts/import",
            data={
                "csrf": csrf.group(1),
                "mode": "merge",
                "account_json": json.dumps(
                    {"accounts": [{"mobile": "5550002", "country_code": "86"}]}
                ),
            },
        )
        assert response.status == 200
        assert len(json.loads((tmp_path / "accounts.json").read_text())["accounts"]) == 2

        response = await client.post(
            "/accounts/update",
            data={
                "csrf": csrf.group(1),
                "index": "1",
                "action": "delete",
            },
        )
        assert response.status == 400
        assert len(json.loads((tmp_path / "accounts.json").read_text())["accounts"]) == 2

        response = await client.get("/accounts/delete?index=1")
        confirmation_body = await response.text()
        assert response.status == 200
        assert "确认删除这个账户" in confirmation_body
        assert "5550002" in confirmation_body

        response = await client.post(
            "/accounts/update",
            data={
                "csrf": csrf.group(1),
                "index": "1",
                "action": "delete",
                "confirm": "delete",
            },
        )
        assert response.status == 200
        assert len(json.loads((tmp_path / "accounts.json").read_text())["accounts"]) == 1

        response = await client.get("/messages?q=测试")
        messages_body = await response.text()
        assert response.status == 200
        assert "测试短信内容" in messages_body
        assert "+8613800000000" in messages_body

        response = await client.post("/save", data={"csrf": "wrong-token"})
        assert response.status == 403

        response = await client.post(
            "/save",
            data={
                "csrf": csrf.group(1),
                "api_id": "123",
                "api_key": "",
                "bot_token": "",
                "target_user_id": "789",
                "allowed_user_ids": "789, 987",
                "message_telegram_bot": "on",
                "message_telegram_user": "on",
                "message_bark": "on",
                "call_telegram_user": "on",
                "call_bark": "on",
                "record_unanswered": "on",
                "record_after_seconds": "25",
                "bark_server_url": "https://api.day.app",
                "bark_device_key": "",
                "bark_group": "Jochen",
                "bark_sound": "",
                "bark_level": "active",
                "bark_continuous_call": "on",
                "new_password": "replacement-password",
                "confirm_password": "replacement-password",
            },
        )
        assert response.status == 200
        assert "设置已保存" in await response.text()
        await asyncio.wait_for(saved.wait(), timeout=1)

        updated = load_config(config_path)
        assert updated.target_user_id == 789
        assert updated.allowed_user_ids == (789, 987)
        assert updated.notifications.record_after_seconds == 25
        assert updated.notifications.message_telegram_bot is True
        assert updated.notifications.message_telegram_user is True
        assert updated.notifications.message_bark is True
        assert updated.notifications.call_telegram_user is True
        assert updated.notifications.call_bark is True
        assert updated.notifications.record_unanswered is True
        assert updated.bark.continuous_call is True
        assert updated.verbose is False
        assert updated.api_key == "secret-api-hash"
        assert updated.bot_token == "secret-bot-token"
        assert updated.web.password == "replacement-password"
    finally:
        await client.close()


def test_telegram_user_can_log_in_from_web_ui(tmp_path, monkeypatch) -> None:
    asyncio.run(_exercise_telegram_web_login(tmp_path, monkeypatch))


async def _exercise_telegram_web_login(tmp_path, monkeypatch) -> None:
    class FakeTelegramClient:
        def __init__(self, session: str, _api_id: int, _api_key: str) -> None:
            self.session = pathlib.Path(session)

        async def connect(self) -> None:
            return None

        async def disconnect(self) -> None:
            return None

        async def send_code_request(self, _phone: str):
            return SimpleNamespace(phone_code_hash="synthetic-hash")

        async def sign_in(self, **_kwargs) -> None:
            connection = sqlite3.connect(f"{self.session}.session")
            connection.execute("CREATE TABLE sessions (auth_key BLOB)")
            connection.execute("INSERT INTO sessions(auth_key) VALUES (?)", (b"key",))
            connection.commit()
            connection.close()

    monkeypatch.setattr(web_module, "TelegramClient", FakeTelegramClient)
    for name in ("monitor", "ca.pem"):
        (tmp_path / name).write_text("test", encoding="utf-8")
    (tmp_path / "accounts.json").write_text(
        '{"accounts":[{"mobile":"13800000001"}]}', encoding="utf-8"
    )
    config_path = tmp_path / "config.toml"
    config_path.write_text(
        """[telegram]
api_key = "api-hash"
api_id = 123
bot_token = "bot-token"
target_user_id = 456

[justcall]
accounts = "accounts.json"
monitor = "monitor"
ca = "ca.pem"

[web]
password = "initial-password"
""",
        encoding="utf-8",
    )
    saved = asyncio.Event()
    config = load_config(config_path)
    admin = WebAdmin(config, saved.set)
    client = TestClient(TestServer(admin.application()))
    await client.start_server()
    try:
        response = await client.post(
            "/login", data={"password": "initial-password"}, allow_redirects=False
        )
        assert response.status == 303
        response = await client.get("/providers/telegram-user")
        body = await response.text()
        csrf = re.search(r'name="csrf" value="([^"]+)"', body)
        assert csrf is not None

        response = await client.post(
            "/providers/telegram-user/send-code",
            data={"csrf": csrf.group(1), "phone": "+8613800000000"},
        )
        sent_body = await response.text()
        assert response.status == 200
        assert "验证码已发送" in sent_body
        assert "+8613800000000" not in sent_body

        response = await client.post(
            "/providers/telegram-user/verify",
            data={"csrf": csrf.group(1), "code": "12345"},
        )
        assert response.status == 200
        assert "Telegram 用户已登录" in await response.text()
        await asyncio.wait_for(saved.wait(), timeout=1)
        assert pathlib.Path(f"{config.session}.session").is_file()
        assert admin._telegram_session_saved()
    finally:
        await client.close()


def test_mobile_push_settings_validate_certificate_before_saving(tmp_path):
    from test_apns import make_certificate
    async def exercise():
        make_certificate(tmp_path / 'push.pem')
        path = tmp_path / 'config.toml'
        path.write_text('[web]\npassword="synthetic-password"\n[apns]\ncertificate_path="push.pem"\n')
        config = load_config(path)
        admin = WebAdmin(config, lambda: None)
        client = TestClient(TestServer(admin.application()))
        await client.start_server()
        try:
            assert (await client.post('/mobile/save', data={}, allow_redirects=False)).status == 302
            await client.post('/login', data={'password': 'synthetic-password'})
            page = await (await client.get('/mobile')).text()
            csrf = re.search(r'name="csrf" value="([^"]+)"', page).group(1)
            form = {'csrf': csrf, 'apns_enabled': 'on', 'apns_bundle_id': 'com.example.wrong'}
            before = path.read_text()
            assert (await client.post('/mobile/save', data=form)).status == 400
            assert path.read_text() == before
            form['apns_bundle_id'] = 'eu.badasstemple.juice'
            assert (await client.post('/mobile/save', data=form)).status == 200
            assert load_config(path).apns.enabled
            assert load_config(path).apns.authentication_method == 'certificate'
            # Turning push off must remain possible even after the cert expires.
            await asyncio.sleep(0.35)
            (tmp_path / 'push.pem').unlink()
            form.pop('apns_enabled')
            assert (await client.post('/mobile/save', data=form)).status == 200
            assert not load_config(path).apns.enabled
        finally:
            await client.close()
    asyncio.run(exercise())

import asyncio
import json
import re
import sqlite3

from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config
from justcall.web import WebAdmin


def test_web_admin_requires_password_and_saves_valid_config(tmp_path) -> None:
    asyncio.run(_exercise_web_admin(tmp_path))


async def _exercise_web_admin(tmp_path) -> None:
    for name in ("monitor", "ca.pem"):
        (tmp_path / name).write_text("test", encoding="utf-8")
    (tmp_path / "accounts.json").write_text(
        json.dumps(
            {
                "app": "rinkx",
                "accounts": [
                    {
                        "mobile": "5550001",
                        "country_code": "86",
                        "label": "测试账户",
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
        assert "secret-api-hash" not in body
        assert "secret-bot-token" not in body
        assert "initial-password" not in body
        csrf = re.search(r'name="csrf" value="([^"]+)"', body)
        assert csrf is not None

        response = await client.get("/accounts")
        accounts_body = await response.text()
        assert response.status == 200
        assert "账户管理" in accounts_body
        assert "+865550001" in accounts_body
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
                "session": ".local/telegram",
                "accounts": "accounts.json",
                "monitor": "monitor",
                "ca": "ca.pem",
                "record_after_seconds": "25",
                "verbose": "on",
                "web_host": "127.0.0.1",
                "web_port": "8080",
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
        assert updated.record_after_seconds == 25
        assert updated.verbose is True
        assert updated.api_key == "secret-api-hash"
        assert updated.bot_token == "secret-bot-token"
        assert updated.web.password == "replacement-password"
    finally:
        await client.close()

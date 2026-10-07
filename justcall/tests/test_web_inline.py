import asyncio
import dataclasses
import json
import re
import sqlite3

from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config
import justcall.web as web_module
from justcall.web import WebAdmin


async def fixture(tmp_path):
    path = tmp_path / "config.toml"
    path.write_text('[web]\npassword="initial-password"\n')
    config = load_config(path)
    config = dataclasses.replace(config, mobile=dataclasses.replace(
        config.mobile, enabled=True, api_token="synthetic-mobile-token-for-testing",
    ))
    config.accounts.parent.mkdir(parents=True, exist_ok=True)
    config.accounts.write_text(json.dumps({"accounts": [{"mobile": "123456789", "country_code": "1"}]}))
    config.session.parent.mkdir(parents=True, exist_ok=True)
    connection = sqlite3.connect(config.session.parent / "events.sqlite3")
    connection.execute("CREATE TABLE messages (account_index INTEGER, account TEXT, sender TEXT, text TEXT, received_at TEXT)")
    for i in range(45):
        text = "literal 100%_ value" if i == 10 else f"Message {i:02d} <script>alert(1)</script>"
        connection.execute("INSERT INTO messages VALUES (?, ?, ?, ?, ?)", (
            i % 2, "+100000001" if i % 2 == 0 else "+100000002", f"sender-{i:02d}", text, "2026-10-05 01:00:00",
        ))
    connection.commit()
    connection.close()
    admin = WebAdmin(config, lambda: None)
    client = TestClient(TestServer(admin.application()))
    await client.start_server()
    await client.post("/login", data={"password": "initial-password"})
    page = await client.get("/messages")
    body = await page.text()
    csrf = re.search(r'name="csrf" value="([^"]+)"', body).group(1)
    return admin, client, csrf


def test_message_pages_keep_search_filters_counts_and_escaped_content(tmp_path):
    async def exercise():
        admin, client, _ = await fixture(tmp_path)
        try:
            page = await client.get("/messages")
            body = await page.text()
            assert body.count('class="message-card"') == 20
            assert "第 1 / 3 页，共 45 条" in body
            assert 'script-src \'self\'' in page.headers["Content-Security-Policy"]
            assert 'connect-src \'self\'' in page.headers["Content-Security-Policy"]
            script = await client.get("/assets/admin.js")
            assert script.content_type == "text/javascript"
            assert "unsafe-inline" not in page.headers["Content-Security-Policy"].split("script-src")[1].split(";")[0]

            response = await client.get("/messages?page=2&page_size=10", headers={"Accept": "application/json"})
            result = await response.json()
            assert (result["page"], result["page_size"], result["total"]) == (2, 10, 45)
            assert result["html"].count('class="message-card"') == 10
            assert "Message 34" in result["html"] and "Message 25" in result["html"]
            assert "Message 35" not in result["html"]
            assert "<script>alert" not in result["html"]
            assert "&lt;script&gt;" in result["html"]

            response = await client.get("/messages", params={"account": "+100000001", "page_size": "10", "page": "2"}, headers={"Accept": "application/json"})
            result = await response.json()
            assert result["total"] == 23 and result["page"] == 2
            assert "+100000002" not in result["html"]
            assert "account=%2B100000001" in result["html"]
            response = await client.get("/messages", params={"q": "%_"}, headers={"Accept": "application/json"})
            result = await response.json()
            assert result["total"] == 1 and "literal 100%_ value" in result["html"]
            response = await client.get("/messages?page=999999999999999999999&page_size=50", headers={"Accept": "application/json"})
            result = await response.json()
            assert (result["page"], result["page_size"]) == (3, 20)
            response = await client.get("/messages?q=missing&page=-1", headers={"Accept": "application/json"})
            result = await response.json()
            assert result["page"] == 1 and result["total"] == 0
        finally:
            await client.close()
            await admin.close()
    asyncio.run(exercise())


def test_inline_token_test_notification_and_account_name_keep_auth_and_unsaved_config(tmp_path, monkeypatch):
    async def exercise():
        admin, client, csrf = await fixture(tmp_path)
        sent = []
        async def bark(config, title, text):
            sent.append(config)
        monkeypatch.setattr(web_module, "send_bark", bark)
        headers = {"Accept": "application/json"}
        try:
            page = await client.get("/mobile")
            assert admin.config.mobile.api_token not in await page.text()
            response = await client.post("/mobile/token", data={}, headers=headers)
            assert response.status == 403
            response = await client.post("/mobile/token", data={"csrf": csrf}, headers=headers)
            assert await response.json() == {"token": admin.config.mobile.api_token}
            assert response.headers["Cache-Control"] == "no-store"
            original = admin.config.path.read_bytes()
            response = await client.post("/notifications/bark/test", data={
                "csrf": csrf, "bark_device_key": "synthetic-bark-key", "bark_group": "Unsaved group",
                "api_id": "unfinished", "new_password": "unfinished", "confirm_password": "",
            }, headers=headers)
            assert response.status == 200
            assert (await response.json())["message"] == "测试通知已发送"
            assert sent[0].group == "Unsaved group"
            assert admin.config.path.read_bytes() == original
            assert not admin.config.bark.device_key

            async def fail_bark(*args):
                raise RuntimeError("Bark connection failed")
            monkeypatch.setattr(web_module, "send_bark", fail_bark)
            response = await client.post("/notifications/bark/test", data={"csrf": csrf, "bark_device_key": "synthetic-key"}, headers=headers)
            assert response.status == 400
            assert (await response.json())["error"] == "无法连接 Bark 服务器"
            response = await client.post("/accounts/update", data={"csrf": csrf, "index": "0", "action": "update", "label": "New label"}, headers=headers)
            assert response.status == 200
            assert (await response.json())["message"] == "账户名称已保存"
            assert json.loads(admin.config.accounts.read_text())["accounts"][0]["label"] == "New label"
            await client.post("/logout", data={"csrf": csrf})
            response = await client.get("/messages", headers=headers)
            assert response.status == 401
            response = await client.post("/mobile/token", data={"csrf": csrf}, headers=headers)
            assert response.status == 401
            assert "token" not in await response.json()
        finally:
            await client.close()
            await admin.close()
    asyncio.run(exercise())

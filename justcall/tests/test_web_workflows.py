import asyncio
import dataclasses
import json
import re

import pytest
from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config, telegram_enabled, validate_runtime, validate_settings
from justcall.daemon import DeliveryStore
from justcall.mobile import MobileBackend
from justcall.web import WebAdmin
import justcall.web as web_module
from test_mobile import ACCOUNT, configuration, device


async def logged_in_admin(config, mobile=None):
    admin = WebAdmin(config, lambda: None, mobile)
    client = TestClient(TestServer(admin.application()))
    await client.start_server()
    await client.post("/login", data={"password": config.web.password})
    page = await (await client.get("/")).text()
    csrf = re.search(r'name="csrf" value="([^"]+)"', page).group(1)
    return admin, client, csrf


def form(csrf, **updates):
    return {
        "csrf": csrf, "api_id": "0", "target_user_id": "0", "call_route": "ios",
        "record_after_seconds": "20", "record_unanswered": "on", **updates,
    }


def test_disabled_telegram_credentials_do_not_block_ios_or_bark_only(tmp_path):
    config = configuration(tmp_path)
    config = dataclasses.replace(config, api_id=123, api_key="retained-key", bot_token="retained-token")
    assert not telegram_enabled(config)
    validate_runtime(config)
    bark_only = dataclasses.replace(config, mobile=dataclasses.replace(config.mobile, enabled=False), notifications=dataclasses.replace(config.notifications, call_ios=False))
    assert not telegram_enabled(bark_only)
    validate_runtime(bark_only)
    enabled = dataclasses.replace(config, notifications=dataclasses.replace(config.notifications, message_telegram_bot=True))
    assert telegram_enabled(enabled)


def test_sms_filter_and_identity_survive_account_deletion(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        other = "+8613800000002"
        store = DeliveryStore(config.session.parent / "events.sqlite3")
        store.add_message({"event_id": "first", "account_index": 0, "account": ACCOUNT, "sender": "10086", "text": "first-account-only"})
        store.add_message({"event_id": "second", "account_index": 1, "account": other, "sender": "10086", "text": "second-account-only"})
        store.close()
        config.accounts.write_text(json.dumps({"accounts": [{"mobile": "13800000002", "country_code": "86"}]}))
        admin, client, _ = await logged_in_admin(config)
        try:
            response = await client.get("/messages", params={"account": other})
            page = await response.text()
            assert "second-account-only" in page
            assert "first-account-only" not in page
            page = await (await client.get("/messages")).text()
            assert f"账户 · {ACCOUNT}" in page
            assert f"账户 · {other}" in page
        finally:
            await client.close()
            await admin.close()
    asyncio.run(exercise())


def test_bark_test_and_failed_save_keep_unsaved_form_without_claiming_saved(tmp_path, monkeypatch):
    async def exercise():
        config = configuration(tmp_path)
        before = config.path.read_bytes()
        sent = []

        async def send(candidate, *_args):
            sent.append(candidate)

        monkeypatch.setattr(web_module, "send_bark", send)
        admin, client, csrf = await logged_in_admin(config)
        values = form(csrf, bark_device_key="typed-key", bark_group="new group", bark_level="timeSensitive", message_bark="on")
        try:
            response = await client.post("/notifications/bark/test", data=values)
            page = await response.text()
            assert response.status == 200
            assert sent[0].device_key == "typed-key"
            assert "测试通知已发送，设置尚未保存" in page
            assert '<span class="success">已保存' not in page
            assert 'name="bark_device_key" type="password" value="typed-key"' in page
            assert 'name="bark_group" type="text" value="new group"' in page
            assert '<option value="timeSensitive" selected>' in page
            assert 'name="message_bark" type="checkbox" checked' in page
            assert config.path.read_bytes() == before
            response = await client.post("/save", data={**values, "new_password": "new-password-1", "confirm_password": "mismatch"})
            page = await response.text()
            assert response.status == 400
            assert 'value="new group"' in page
            assert 'value="typed-key"' in page
            assert config.path.read_bytes() == before
        finally:
            await client.close()
            await admin.close()
    asyncio.run(exercise())


def test_web_reloads_wait_for_calls_but_rename_and_password_do_not_reload(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        mobile = MobileBackend(config)
        mobile.devices = {"phone": device()}
        admin, client, csrf = await logged_in_admin(config, mobile)
        admin.calls_active = lambda: True
        reloads = []
        admin._schedule_reload = lambda: reloads.append(True)
        original_config = config.path.read_bytes()
        original_accounts = config.accounts.read_bytes()
        try:
            response = await client.post("/save", data=form(csrf, bark_group="changed"))
            assert response.status == 400
            assert "通话结束后保存" in await response.text()
            assert config.path.read_bytes() == original_config
            response = await client.post("/accounts/import", data={"csrf": csrf, "account_json": json.dumps({"accounts": [{"mobile": "13800000002", "country_code": "86"}]})})
            assert response.status == 400
            assert config.accounts.read_bytes() == original_accounts
            response = await client.post("/mobile/save", data={"csrf": csrf, "mobile_enabled": "on", "apns_bundle_id": "com.example.changed"})
            assert response.status == 400
            assert 'value="com.example.changed"' in await response.text()
            assert config.path.read_bytes() == original_config
            response = await client.post("/accounts/update", data={"csrf": csrf, "index": "0", "action": "update", "label": "Renamed"})
            assert response.status == 200
            page = await response.text()
            assert "账户名称已保存" in page
            assert 'action="/accounts/import"' in page
            assert json.loads(config.accounts.read_text())["accounts"][0]["label"] == "Renamed"
            response = await client.post("/save", data=form(csrf, new_password="changed-password", confirm_password="changed-password"))
            assert response.status == 200
            page = await response.text()
            assert "设置已保存" in page
            assert 'action="/save"' in page
            assert not reloads
            assert not admin.reloading and not mobile.reloading
            assert (await client.get("/", allow_redirects=False)).status == 200
            admin.calls_active = lambda: False
            response = await client.post("/save", data=form(csrf, bark_group="changed"))
            assert response.status == 200
            assert reloads == [True]
            assert admin.reloading and mobile.reloading
            with pytest.raises(RuntimeError, match="正在更新"):
                await mobile.command("phone", {"type": "dial_call"})
        finally:
            await client.close()
            await admin.close()
            await mobile.close()
    asyncio.run(exercise())


def test_settings_can_be_saved_before_accounts_and_runtime_files_exist(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        for path in (config.accounts, config.monitor, config.ca):
            path.unlink()
        validate_settings(config)
        with pytest.raises(ValueError, match="accounts export not found"):
            validate_runtime(config)
        admin, client, csrf = await logged_in_admin(config)
        try:
            response = await client.post("/save", data=form(csrf, new_password="first-new-password", confirm_password="first-new-password"))
            assert response.status == 200
            assert load_config(config.path).web.password == "first-new-password"
        finally:
            await client.close()
            await admin.close()
    asyncio.run(exercise())

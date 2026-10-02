import asyncio
import dataclasses
import json
import re

import pytest
from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config, telegram_enabled, validate_runtime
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

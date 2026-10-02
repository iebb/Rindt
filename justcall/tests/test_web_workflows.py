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

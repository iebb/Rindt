import asyncio
import dataclasses
import re
from types import SimpleNamespace

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config, save_config
from justcall.web import WebAdmin


def test_mobile_setup_call_route_and_private_configuration(tmp_path) -> None:
    asyncio.run(_exercise_mobile_setup(tmp_path))


async def _exercise_mobile_setup(tmp_path) -> None:
    config_path = tmp_path / "config.toml"
    config_path.write_text('[web]\npassword = "initial-password"\n', encoding="utf-8")
    config = load_config(config_path)
    for path in (config.accounts, config.monitor, config.ca):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("{}", encoding="utf-8")
    config = dataclasses.replace(
        config,
        apns=dataclasses.replace(
            config.apns, team_id="hidden-team", key_id="hidden-key",
            bundle_id="com.example.from-config",
        ),
    )
    save_config(config)

    class Backend:
        account_sessions = SimpleNamespace(owners={})
        accounts = {"<untrusted-account>": {}}

        def incoming_route(self, account):
            return "ios"

        def add_routes(self, app):
            app.add_routes([web.get("/api/mobile/example", self.example)])

        async def example(self, _request):
            return web.json_response({"ok": True})

        def status(self):
            return {"devices": [{
                "device_id": "sample-phone",
                "accounts": ["<untrusted-account>"],
                "environment": "production",
                "connected": True,
                "apns_registered": True,
                "voip_registered": False,
                "apns_token": "never-show-device-token",
            }]}

    admin = WebAdmin(config, lambda: None, Backend())
    client = TestClient(TestServer(admin.application()))
    await client.start_server()
    try:
        response = await client.get("/mobile", allow_redirects=False)
        assert response.status == 302
        response = await client.get("/help", allow_redirects=False)
        assert response.status == 302
        await client.post("/login", data={"password": "initial-password"})
        response = await client.get("/help")
        help_body = await response.text()
        assert response.status == 200
        assert "使用帮助" in help_body
        assert "使用 Jochen 登录" in help_body
        assert "同步到 Jochen" in help_body
        assert "Ubuntu" not in help_body
        assert "scripts/build-linux.sh" not in help_body
        assert ".p8" not in help_body
        response = await client.get("/mobile")
        body = await response.text()
        csrf = re.search(r'name="csrf" value="([^"]+)"', body).group(1)
        assert "生产 / TestFlight" in body
        assert "&lt;untrusted-account&gt;" in body
        assert "never-show-device-token" not in body
        assert "hidden-team" not in body
        assert "hidden-key" not in body
        assert ".p8" not in body
        assert "apns_key_path" not in body
        assert 'name="apns_bundle_id" type="text" value="com.example.from-config"' in body
        assert "不影响 Rindt 主动拨号" in body
        response = await client.get("/api/mobile/example")
        assert await response.json() == {"ok": True}

        response = await client.post("/mobile/save", data={"mobile_enabled": "on"})
        assert response.status == 403
        response = await client.post(
            "/mobile/save", data={"csrf": csrf, "mobile_enabled": "on"}
        )
        assert response.status == 200
        saved = load_config(config_path)
        assert saved.mobile.enabled
        assert len(saved.mobile.api_token) >= 24
        assert saved.apns.key_id == "hidden-key"
        assert saved.apns.bundle_id == "com.example.from-config"
        response = await client.get("/mobile")
        assert saved.mobile.api_token not in await response.text()
        response = await client.post("/mobile/token", data={"csrf": csrf})
        assert saved.mobile.api_token in await response.text()

        response = await client.post("/mobile/save", data={
            "csrf": csrf, "mobile_enabled": "on",
            "apns_bundle_id": "  com.example.custom-ios  ",
        })
        assert response.status == 200
        saved = load_config(config_path)
        assert saved.apns == dataclasses.replace(config.apns, bundle_id="com.example.custom-ios")
        response = await client.get("/mobile", allow_redirects=False)
        assert response.status == 200
        body = await response.text()
        assert 'name="apns_bundle_id" type="text" value="com.example.custom-ios"' in body
        response = await client.post("/mobile/save", data={
            "csrf": csrf, "mobile_enabled": "on", "apns_bundle_id": " ",
        })
        assert response.status == 400
        assert "请填写 iOS 包名" in await response.text()
        assert load_config(config_path).apns == saved.apns

        # Saving a form without this field must retain the customized identifier.
        response = await client.post("/mobile/save", data={"csrf": csrf, "mobile_enabled": "on"})
        assert response.status == 200
        assert load_config(config_path).apns == saved.apns

        settings = {"csrf": csrf, "api_id": "0", "target_user_id": "0", "record_after_seconds": "20"}
        response = await client.post("/save", data={**settings, "call_route": "ios"})
        assert response.status == 200
        saved = load_config(config_path)
        assert saved.apns.bundle_id == "com.example.custom-ios"
        assert saved.notifications.call_ios
        assert not saved.notifications.call_telegram_user
        response = await client.get("/")
        body = await response.text()
        assert 'name="call_route" type="radio" value="ios" checked' in body
        assert 'name="call_telegram_user" type="checkbox"' not in body
        assert "默认来电接听方式" in body
        assert "不影响 Rindt 主动拨号" in body

        response = await client.post("/mobile/save", data={"csrf": csrf})
        assert response.status == 400
        assert "关闭接入前" in await response.text()
        assert load_config(config_path).mobile.enabled
        response = await client.post("/save", data={**settings, "call_route": "invalid"})
        assert response.status == 400
        response = await client.post(
            "/save", data={**settings, "call_telegram_user": "on", "call_ios": "on"}
        )
        assert response.status == 400
        assert "只能选择一个" in await response.text()
        response = await client.post("/save", data={**settings, "call_route": "none"})
        assert response.status == 200
        saved = load_config(config_path)
        assert not saved.notifications.call_ios
        assert not saved.notifications.call_telegram_user
    finally:
        await client.close()

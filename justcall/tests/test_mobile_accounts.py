import asyncio
import dataclasses
import json

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.accounts import merge_account_document
from justcall.mobile import MobileBackend
from justcall.web import WebAdmin
from test_mobile import ACCOUNT, TOKEN, Writer, configuration, device, ringing


HEADERS = {"Authorization": "Bearer " + TOKEN}


def credentials(**overrides):
    return {
        "mobile": "13800000001", "country_code": "86", "user_id": ACCOUNT,
        "http_token": "synthetic-new-http", "sip_password_enc": "synthetic-new-sip",
        "device_id": "existing-phone-id", "label": "", "login_expired": False,
        **overrides,
    }


@pytest.mark.parametrize("cached_token", [{}, {"phone_login_token": ""}])
def test_mobile_upload_without_cached_router_token_has_complete_credentials(tmp_path, cached_token):
    async def exercise():
        config = configuration(tmp_path)
        config.accounts.unlink()
        reloads = []
        backend = MobileBackend(config, on_accounts_saved=lambda: reloads.append(True))
        admin = WebAdmin(config, lambda: None, mobile=backend)
        client = TestClient(TestServer(admin.application()))
        await client.start_server()
        try:
            account = credentials(**cached_token)
            response = await client.post("/api/mobile/accounts/import", headers=HEADERS, json={"accounts": [account]})
            assert response.status == 200
            assert (await response.json())["accounts"] == [account]
            assert json.loads(config.accounts.read_text())["accounts"] == [account]
            assert reloads == [True]
            await client.post("/login", data={"password": config.web.password})
            page = await (await client.get("/accounts")).text()
            assert "凭据完整" in page
            assert "凭据不完整" not in page
            assert account["http_token"] not in page
            assert account["sip_password_enc"] not in page
            # The optional Router token must not mask a genuinely missing login
            # or SIP credential when the account page reads an older export.
            for missing in ("http_token", "sip_password_enc"):
                config.accounts.write_text(json.dumps({"accounts": [{**account, missing: ""}]}))
                page = await (await client.get("/accounts")).text()
                assert "凭据不完整" in page
                assert "凭据完整" not in page
        finally:
            await client.close()
            await admin.close()
            await backend.close()
    asyncio.run(exercise())


def test_bootstrap_needs_only_token_and_preserves_device_subscriptions(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        original = credentials(label="原账户")
        config.accounts.write_text(json.dumps({"accounts": [original]}))
        backend = MobileBackend(config)
        backend.devices = {"old-phone": device()}
        backend._save_devices()
        registration = config.mobile.devices.read_bytes()
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            denied = await client.get("/api/mobile/bootstrap")
            assert denied.status == 401
            assert (await denied.json())["code"] == "invalid_token"
            response = await client.get("/api/mobile/bootstrap", headers=HEADERS)
            assert response.status == 200
            assert response.headers["Cache-Control"] == "no-store"
            assert await response.json() == {"accounts": [original]}
            assert config.mobile.devices.read_bytes() == registration
            assert len(backend.devices) == 1
            # Old exports can still be discovered; the phone can show which need
            # renewed credentials rather than forcing a new login for everyone.
            config.accounts.write_text(json.dumps({"accounts": [{"mobile": "13800000001"}]}))
            response = await client.get("/api/mobile/bootstrap", headers=HEADERS)
            assert (await response.json())["accounts"] == [{"mobile": "13800000001"}]
            config.accounts.write_text('{"accounts": []}')
            assert await (await client.get("/api/mobile/bootstrap", headers=HEADERS)).json() == {"accounts": []}
            config.accounts.unlink()
            assert await (await client.get("/api/mobile/bootstrap", headers=HEADERS)).json() == {"accounts": []}
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_import_updates_credentials_preserves_metadata_and_reloads_after_response(tmp_path, monkeypatch):
    async def exercise():
        config = configuration(tmp_path)
        other = credentials(mobile="13800000002", user_id="+8613800000002", label="其他账户")
        old = credentials(label="服务器名称", avatar_url="https://example.test/a.png", sip_password="old-plain")
        config.accounts.write_text(json.dumps({"app": "rindt", "version": 2, "accounts": [old, other]}))
        received_eof = False
        reloads = []
        real_eof = web.StreamResponse.write_eof

        async def write_eof(response, *args, **kwargs):
            nonlocal received_eof
            await real_eof(response, *args, **kwargs)
            received_eof = True

        monkeypatch.setattr(web.StreamResponse, "write_eof", write_eof)

        def reload():
            assert received_eof
            reloads.append(True)

        backend = MobileBackend(config, on_accounts_saved=reload)
        backend.devices = {"phone": device()}
        backend.attach_monitor(Writer())
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            response = await client.post("/api/mobile/accounts/import", headers=HEADERS, json={"accounts": [credentials(label="手机名称", avatar_url="")]})
            assert response.status == 200
            accounts = (await response.json())["accounts"]
            assert accounts[0]["http_token"] == "synthetic-new-http"
            assert accounts[0]["label"] == "服务器名称"
            assert accounts[0]["avatar_url"] == "https://example.test/a.png"
            assert "sip_password" not in accounts[0]
            assert accounts[1] == other
            assert json.loads(config.accounts.read_text())["accounts"] == accounts
            assert json.loads(config.accounts.read_text())["version"] == 2
            assert config.accounts.stat().st_mode & 0o777 == 0o600
            assert reloads == [True]
            assert backend.devices["phone"] == device()
            assert backend.reloading
            blocked = await client.post("/api/mobile/accounts/import", headers=HEADERS, json={"accounts": [credentials()]})
            assert blocked.status == 503
            assert (await blocked.json())["code"] == "reloading"
            with pytest.raises(RuntimeError, match="正在更新"):
                await backend.command("phone", {"type": "dial_call", "account": ACCOUNT, "request_id": "new", "number": "+123456789"})
            assert await backend.handle_event(ringing())
            assert backend.calls == {}
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("ios_calls,pending", [(True, False), (False, False), (True, True), (False, "telegram")])
def test_import_during_any_call_leaves_credentials_unchanged(tmp_path, ios_calls, pending):
    async def exercise():
        config = configuration(tmp_path)
        config = dataclasses.replace(config, notifications=dataclasses.replace(config.notifications, call_ios=ios_calls))
        backend = MobileBackend(config, on_accounts_saved=lambda: pytest.fail("must not reload"))
        original = config.accounts.read_bytes()
        if pending == "telegram":
            backend.other_calls_active = lambda: True
        elif pending:
            backend.outgoing[(0, "pending")] = "phone"
        else:
            await backend.handle_event(ringing())
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            response = await client.post("/api/mobile/accounts/import", headers=HEADERS, json={"accounts": [credentials()]})
            assert response.status == 409
            assert (await response.json())["code"] == "call_in_progress"
            assert config.accounts.read_bytes() == original
            assert not backend.reloading
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("invalid", [
    {"accounts": []}, {"accounts": [credentials(http_token="")]},
    {"accounts": [credentials(sip_password_enc="")]},
    {"accounts": [credentials(login_expired=True)]},
    {"accounts": [credentials(user_id="+8613800000002")]},
    {"accounts": [credentials(), credentials()]},
])
def test_import_rejects_incomplete_accounts_without_writing(tmp_path, invalid):
    async def exercise():
        config = configuration(tmp_path)
        backend = MobileBackend(config, on_accounts_saved=lambda: pytest.fail("must not reload"))
        original = config.accounts.read_bytes()
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            assert (await client.post("/api/mobile/accounts/import", json=invalid)).status == 401
            response = await client.post("/api/mobile/accounts/import", headers=HEADERS, json=invalid)
            assert response.status == 400
            assert (await response.json())["code"] == "invalid_accounts"
            assert config.accounts.read_bytes() == original
            assert not backend.reloading
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_merge_matches_e164_without_plus_and_preserves_unknown_server_metadata():
    old = credentials(user_id=ACCOUNT.lstrip("+"), label="服务器名称", server_tag="keep")
    document = merge_account_document({"accounts": [old]}, [credentials()])
    assert len(document["accounts"]) == 1
    assert document["accounts"][0]["label"] == "服务器名称"
    assert document["accounts"][0]["server_tag"] == "keep"

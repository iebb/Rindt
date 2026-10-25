import asyncio
import dataclasses
import json
import re
from types import SimpleNamespace

import pytest

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.mobile import MobileBackend, _registration_origin
from justcall.web import WebAdmin
from test_mobile import configuration, ACCOUNT, TOKEN

KEY = "rindt_" + "a" * 43
OTHER_KEY = "rindt_" + "b" * 43
OTHER_ACCOUNT = "+8613800000002"


def test_device_keys_are_pending_scoped_persistent_and_revocable(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        config = dataclasses.replace(config, mobile=dataclasses.replace(config.mobile, api_token=""))
        config.accounts.write_text(json.dumps({"accounts": [
            {"mobile": "13800000001", "country_code": "86", "http_token": "first-account-secret"},
            {"mobile": "13800000002", "country_code": "86", "http_token": "second-account-secret"},
        ]}))
        backend = MobileBackend(config, lambda: None)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        headers = {"Authorization": "Bearer " + KEY}
        other_headers = {"Authorization": "Bearer " + OTHER_KEY}
        async def provision(identifier, auth):
            return await client.post("/api/mobile/device-token", headers=auth,
                                     json={"device_id": identifier, "environment": "production", "apns_token": "ab" * 32})
        try:
            assert (await client.get("/api/mobile/bootstrap", headers={"Authorization": "Bearer " + TOKEN})).status == 401
            assert (await provision("one", headers)).status == 200
            response = await client.get("/api/mobile/bootstrap", headers=headers)
            assert response.status == 403
            assert (await response.json())["code"] == "pairing_pending"
            # Retries keep the same key and cannot self-assign server accounts.
            assert (await provision("one", headers)).status == 200
            assert backend.devices["one"]["accounts"] == []
            assert (await provision("one", other_headers)).status == 403
            assert (await provision("two", other_headers)).status == 200
            backend.link_device(KEY, [ACCOUNT])
            backend.link_device(OTHER_KEY, [OTHER_ACCOUNT])
            response = await client.get("/api/mobile/bootstrap", headers=headers)
            text = await response.text()
            assert response.status == 200
            assert "first-account-secret" in text and "second-account-secret" not in text
            assert (await client.get("/api/mobile/accounts?device_id=two", headers=headers)).status == 403
            # Body and query IDs may never impersonate another phone.
            for path, method, body in [
                ("/api/mobile/register", "post", {"device_id": "two", "environment": "production", "accounts": []}),
                ("/api/mobile/register", "delete", {"device_id": "two"}),
                ("/api/mobile/preferences", "post", {"device_id": "two", "incoming_accounts": []}),
                ("/api/mobile/session/acquire", "post", {"device_id": "two", "account": OTHER_ACCOUNT, "session_id": "12345678-1234-1234-1234-123456789012"}),
            ]:
                assert (await getattr(client, method)(path, headers=headers, json=body)).status == 403
            assert (await client.post("/api/mobile/register", headers=headers, json={"device_id": "one", "environment": "production", "accounts": [OTHER_ACCOUNT]})).status == 400
            assert (await client.post("/api/mobile/accounts/import", headers=headers, json={"accounts": [{"mobile": "13800000002", "country_code": "86", "http_token": "replacement", "sip_password_enc": "sip"}]})).status == 403
            assert (await client.get("/api/mobile/messages?device_id=one&account=%2B8613800000002", headers=headers)).status == 403
            assert (await client.post("/api/mobile/register", headers=headers, json={"device_id": "one", "environment": "production", "accounts": [ACCOUNT]})).status == 200
            assert backend.devices["one"]["allowed_accounts"] == [ACCOUNT]
            assert (await provision("one", headers)).status == 200
            assert backend.devices["one"]["approved"]
            stored = config.mobile.devices.read_text()
            assert KEY not in stored and OTHER_KEY not in stored
            restored = MobileBackend(config)
            assert restored.devices["one"]["approved"]
            await restored.close()
            socket = await client.ws_connect("/api/mobile/ws?device_id=one", headers=headers)
            assert (await socket.receive_json())["type"] == "snapshot"
            await backend.revoke_device("one")
            assert (await client.get("/api/mobile/bootstrap", headers=headers)).status == 401
            await socket.close()
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_device_link_requires_admin_session_and_csrf(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        backend = MobileBackend(config)
        backend.devices["one"] = {"key_hash": backend._key_hash(KEY), "approved": False,
                                  "allowed_accounts": [], "accounts": [], "environment": "production"}
        admin = WebAdmin(config, lambda: None, mobile=backend)
        client = TestClient(TestServer(admin.application()))
        await client.start_server()
        try:
            assert (await client.post("/mobile/device/link", data={"device_key": KEY}, allow_redirects=False)).status == 302
            await client.post("/login", data={"password": "synthetic-password"})
            page = await (await client.get("/mobile")).text()
            assert "等待关联" in page and KEY not in page
            csrf = re.search(r'name="csrf" value="([^"]+)"', page).group(1)
            assert (await client.post("/mobile/device/link", data={"device_key": KEY, "accounts": ACCOUNT})).status == 403
            response = await client.post("/mobile/device/link", data={"csrf": csrf, "device_key": KEY, "accounts": ACCOUNT})
            assert response.status == 200
            assert backend.devices["one"]["approved"]
            assert KEY not in await response.text()
            backend.account_sessions.owners[ACCOUNT] = {"device_id": "one"}
            assert (await client.post("/mobile/device/revoke", data={"csrf": csrf, "device_id": "one"})).status == 400
            assert "one" in backend.devices
            backend.account_sessions.owners.clear()
            assert (await client.post("/mobile/device/revoke", data={"csrf": csrf, "device_id": "one"})).status == 200
            assert "one" not in backend.devices
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_approved_phone_upload_only_returns_its_accounts_and_keeps_the_grant(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        backend = MobileBackend(config, lambda: None)
        backend.devices["phone"] = {"key_hash": backend._key_hash(KEY), "approved": True,
                                    "allowed_accounts": [], "accounts": [], "environment": "production"}
        backend._save_devices()
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            response = await client.post("/api/mobile/accounts/import", headers={"Authorization": "Bearer " + KEY},
                json={"accounts": [{"mobile": "13800000002", "country_code": "86", "http_token": "new-account-token", "sip_password_enc": "new-sip-secret"}]})
            assert response.status == 200
            assert [a["mobile"] for a in (await response.json())["accounts"]] == ["13800000002"]
            assert len(json.loads(config.accounts.read_text())["accounts"]) == 2
            restarted = MobileBackend(config)
            assert restarted.devices["phone"]["allowed_accounts"] == [OTHER_ACCOUNT]
            await restarted.close()
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_registration_quota_is_per_forwarded_client_at_local_gateway(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        async def provision(identifier, address):
            return await client.post("/api/mobile/device-token", headers={
                "Authorization": "Bearer " + KEY, "X-Forwarded-For": address,
            }, json={"device_id": identifier, "environment": "production"})
        try:
            for address in ("192.0.2.10", "2001:db8::10"):
                for index in range(10):
                    assert (await provision(f"phone-{len(backend.devices)}", address)).status == 200
                assert (await provision("excess", address)).status == 429
            # A lost registration response may still be retried after the quota.
            assert (await provision("phone-0", "192.0.2.10")).status == 200
            assert len(backend.devices) == 20
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("peer,forwarded,expected", [
    ("192.0.2.1", "198.51.100.10", "192.0.2.1"),
    ("2001:db8::1", "198.51.100.10", "2001:db8::1"),
    ("127.0.0.1", "198.51.100.10, 192.0.2.1", "127.0.0.1"),
    ("127.0.0.1", "invalid", "127.0.0.1"),
    ("::1", "2001:0db8::10", "2001:db8::10"),
    ("127.0.0.1", "", "127.0.0.1"),
])
def test_forwarded_registration_address_requires_one_ip_and_loopback_peer(peer, forwarded, expected):
    request = SimpleNamespace(remote=peer, headers={"X-Forwarded-For": forwarded})
    assert _registration_origin(request) == expected

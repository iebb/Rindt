import asyncio
import dataclasses
import json
import re
from types import SimpleNamespace

from aiohttp.test_utils import TestClient, TestServer

from justcall.daemon import _dispatch, _reset_mobile_bridge
from justcall.mobile import MobileBackend
from justcall.runtime_status import initial_account_state, merge_account_event, public_account_state
from justcall.web import WebAdmin
from test_mobile import ACCOUNT, configuration, device, ringing, Writer
from test_mobile_direct_media import media_offer


def test_expired_authentication_stays_paused_until_explicit_restore():
    state = initial_account_state({"mobile": "13800000001", "country_code": "86"}, 0)
    accounts = {ACCOUNT: state}
    def apply(kind, **fields):
        return merge_account_event(accounts, {"type": kind, "account": ACCOUNT, **fields})
    apply("status", state="connecting")
    assert state["state"] == "connecting"
    apply("auth", state="expired", error_code="authentication_expired")
    assert state["auth_expired"] is True and state["state"] == "paused"
    for kind, fields in (("ready", {}), ("auth", {"state": "unknown"}), ("auth", {"state": "valid"}), ("status", {"state": "reconnecting"})):
        apply(kind, **fields)
        assert state["state"] == "paused" and state["auth_expired"] is True
    apply("account_control", state="resuming")
    apply("auth", state="valid")
    assert state["auth_expired"] is False
    apply("status", state="failed", error_code="connection_failed", error="private provider details")
    assert state["state"] == "failed" and state["auth_expired"] is False
    assert "private provider details" not in json.dumps(public_account_state(state))
    apply("status", state="reconnecting")
    assert state["state"] == "reconnecting" and state["error_code"] == ""
    apply("ready")
    assert state["state"] == "online" and "error" not in public_account_state(state)
    apply("status", error="legacy timeout")
    assert state["state"] == "failed" and state["auth_expired"] is False
    assert merge_account_event(accounts, {"type": "auth", "account": "+19999999", "state": "expired"}) is None


def test_tg_only_web_status_is_authenticated_and_survives_bridge_retry(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        config = dataclasses.replace(config, mobile=dataclasses.replace(config.mobile, enabled=False))
        stored = {"mobile": "13800000001", "country_code": "86", "http_token": "hidden-http-token", "sip_password_enc": "hidden-sip", "cs_forward": "2"}
        config.accounts.write_text(json.dumps({"accounts": [stored]}))
        admin = WebAdmin(config, lambda: None)
        client = TestClient(TestServer(admin.application()))
        await client.start_server()
        statuses = []
        async def status(value):
            statuses.append(value)
        sink = SimpleNamespace(status=status)
        async def dispatch(kind, **values):
            await _dispatch({"type": kind, "account": ACCOUNT, "account_index": 0, **values}, sink, None, admin=admin)
        try:
            denied = await client.get("/api/admin/status", allow_redirects=False)
            assert denied.status == 401 and denied.content_type == "application/json"
            await client.post("/login", data={"password": "synthetic-password"})
            html = await (await client.get("/accounts")).text()
            assert 'data-live-accounts' in html and 'data-live-account=' in html
            assert 'title="托管状态来自上次账户同步"' in html
            assert 'id="account-import"' in html
            before = config.accounts.read_bytes()
            await dispatch("status", state="connecting")
            await dispatch("auth", state="expired", error_code="authentication_expired", error="do not expose authentication secret")
            await dispatch("ready", state="online")
            await dispatch("auth", state="unknown")
            response = await client.get("/api/admin/status")
            value = await response.json()
            account = value["accounts"][0]
            assert response.headers["Cache-Control"] == "no-store"
            assert account["state"] == "paused" and account["auth_expired"] is True
            assert "接听已暂停" in account["html"] and "登录已失效" in account["html"]
            assert "在 Rindt 重新登录" in account["html"] and 'href="#account-import"' in account["html"]
            for private in ("hidden-http-token", "hidden-sip", "synthetic-pairing-token", "authentication secret", "cs_forward"):
                assert private not in json.dumps(value)
            assert len(statuses) == 2
            await _reset_mobile_bridge(None, admin)
            value = await (await client.get("/api/admin/status")).json()
            assert value["accounts"][0]["state"] == "paused"
            assert value["accounts"][0]["auth_expired"] is True
            await dispatch("auth", state="valid")
            assert (await (await client.get("/api/admin/status")).json())["accounts"][0]["auth_expired"] is True
            await dispatch("account_control", state="resuming")
            await dispatch("auth", state="valid")
            await dispatch("ready")
            value = await (await client.get("/api/admin/status")).json()
            assert value["accounts"][0]["auth_expired"] is False
            assert "重新登录" not in value["accounts"][0]["html"]
            assert config.accounts.read_bytes() == before
        finally:
            await client.close()
            await admin.close()
    asyncio.run(exercise())


def test_mobile_snapshots_match_web_auth_without_provider_error_details(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        backend = MobileBackend(config)
        backend.devices = {"one": device()}
        queue = asyncio.Queue()
        backend.connections["one"] = (None, queue)
        admin = WebAdmin(config, lambda: None, backend)
        async def status(_event):
            pass
        try:
            for event in (
                {"type": "auth", "state": "expired", "error_code": "authentication_expired"},
                {"type": "ready", "state": "online"},
                {"type": "auth", "state": "unknown"},
                {"type": "status", "state": "failed", "error_code": "connection_failed", "error": "private-error-token"},
            ):
                await _dispatch({"account": ACCOUNT, "account_index": 0, **event}, SimpleNamespace(status=status), None, mobile=backend, admin=admin)
            mobile = backend._visible_accounts(backend.devices["one"], "one")[0]
            assert mobile.pop("reception_owner") == "unknown"
            mobile.pop("credential_revision")
            assert mobile.pop("incoming_route") == "default"
            assert mobile.pop("effective_incoming_route") == "ios"
            assert mobile == public_account_state(admin.account_states[ACCOUNT])
            assert mobile["state"] == "paused" and mobile["auth_expired"] is True
            events = []
            while not queue.empty():
                events.append(queue.get_nowait())
            assert all(event["auth_expired"] for event in events)
            assert "private-error-token" not in json.dumps(events)
        finally:
            backend.connections.clear()
            await backend.close()
            await admin.close()
    asyncio.run(exercise())


def test_media_status_needs_current_ready_and_stops_claiming_connected_on_disconnect(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        backend.attach_monitor(Writer())
        backend.devices = {"one": device()}
        backend.connections["one"] = (None, asyncio.Queue())
        def state():
            return backend.status()["devices"][0]["media_state"]
        control = {"account": ACCOUNT, "call_id": "direct-call", "media_revision": 1}
        try:
            await backend.handle_event(ringing("direct-call"))
            await backend.command("one", {**control, "type": "answer_call", "media_mode": "direct_mobile"})
            offer = media_offer()
            await backend.handle_event(offer)
            assert state() == "connecting"
            await backend.command("one", {**control, "type": "call_media_ready"})
            assert state() == "direct"
            await backend.handle_event(offer)
            assert state() == "direct"
            backend.connections.clear()
            assert state() == "reconnecting"
            backend.connections["one"] = (None, asyncio.Queue())
            await backend.command("one", {**control, "type": "call_media_fallback"})
            assert state() == "switching"
            await backend.command("one", {**control, "type": "call_media_ready"})
            assert state() == "switching"
            await backend.handle_event({**offer, "state": "relay", "media_mode": "relay", "media_fields": {}})
            assert state() == "relay"
            await backend.handle_event({**ringing("direct-call"), "state": "ended"})
            assert state() == ""
        finally:
            backend.connections.clear()
            await backend.close()
    asyncio.run(exercise())


def test_drafts_and_delete_confirmation_follow_stable_key_after_reordering(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        first = {"mobile": "13800000001", "country_code": "86", "label": "First"}
        second = {"mobile": "13800000002", "country_code": "86", "label": "Second"}
        second_key = "+8613800000002"
        config.accounts.write_text(json.dumps({"accounts": [first, second]}))
        admin = WebAdmin(config, lambda: None)
        client = TestClient(TestServer(admin.application()))
        await client.start_server()
        try:
            await client.post("/login", data={"password": "synthetic-password"})
            html = await (await client.get("/accounts")).text()
            csrf = re.search(r'name="csrf" value="([^"]+)"', html).group(1)
            assert f'name="account_key" value="{second_key}"' in html
            config.accounts.write_text(json.dumps({"accounts": [second]}))
            form = {"csrf": csrf, "index": "1", "account_key": second_key, "action": "update", "label": "Unsaved draft"}
            response = await client.post("/accounts/update", data=form, headers={"Accept": "application/json"})
            assert response.status == 200
            assert json.loads(config.accounts.read_text())["accounts"][0]["label"] == "Unsaved draft"
            confirmation = await client.get("/accounts/delete", params={"index": "1", "account_key": second_key})
            assert confirmation.status == 200
            assert f'name="account_key" value="{second_key}"' in await confirmation.text()
            config.accounts.write_text(json.dumps({"accounts": [first, second]}))
            response = await client.post("/accounts/update", data={**form, "index": "0", "action": "delete", "confirm": "delete"})
            assert response.status == 200
            assert json.loads(config.accounts.read_text())["accounts"] == [first]
            response = await client.post("/accounts/update", data=form, headers={"Accept": "application/json"})
            assert response.status == 400 and "已移除" in (await response.json())["error"]
            assert json.loads(config.accounts.read_text())["accounts"] == [first]
        finally:
            await client.close()
            await admin.close()
    asyncio.run(exercise())

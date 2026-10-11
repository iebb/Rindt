import asyncio
import json
import re
import uuid

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.account_sessions import SessionError
from justcall.accounts import credential_revision
from justcall.mobile import MobileBackend
from justcall.web import WebAdmin
from test_account_sessions import ControlWriter, acknowledge
from test_mobile import ACCOUNT, TOKEN, configuration, device
from test_mobile_accounts import credentials

HEADERS = {"Authorization": "Bearer " + TOKEN}


def test_verified_resume_clears_expiry_in_mobile_snapshot(tmp_path):
    async def exercise():
        backend, writer, _ = setup(tmp_path)
        try:
            await backend.handle_event({"type": "auth", "account": ACCOUNT, "state": "expired"})
            returning = asyncio.create_task(backend.account_sessions.release(
                ACCOUNT, "one", str(uuid.uuid4()), explicit_restore=True))
            command = await asyncio.wait_for(writer.queue.get(), 1)
            await backend.handle_event({"type": "auth", "account": ACCOUNT, "state": "valid"})
            assert backend._visible_accounts(backend.devices["one"], "one")[0]["state"] == "paused"
            await backend.handle_event({"type": "account_control", "account": ACCOUNT,
                                        "state": "resuming", "request_id": command["request_id"]})
            await returning
            await backend.handle_event({"type": "ready", "account": ACCOUNT})
            state = backend._visible_accounts(backend.devices["one"], "one")[0]
            assert state["state"] == "online" and state["auth_expired"] is False
        finally:
            await backend.close()
    asyncio.run(exercise())


def setup(tmp_path):
    config = configuration(tmp_path)
    account = credentials(http_token="old-http")
    config.accounts.write_text(json.dumps({"accounts": [account]}))
    backend = MobileBackend(config, on_accounts_saved=lambda: None)
    backend.devices = {"one": device(), "two": device()}
    writer = ControlWriter()
    backend.attach_monitor(writer)
    return backend, writer, credential_revision(account)


async def acquire(backend, writer, session_id=None, **kwargs):
    session_id = session_id or str(uuid.uuid4())
    request = asyncio.create_task(backend.account_sessions.acquire(ACCOUNT, "one", session_id, **kwargs))
    await acknowledge(backend, writer, "paused")
    await request
    return session_id


def test_invalidate_lease_is_durable_cancels_reclaim_and_never_resumes(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        sessions = backend.account_sessions
        session_id = await acquire(backend, writer, leased=True)
        sessions.report_activity(ACCOUNT, "one", session_id, active=False)
        await sessions.invalidate(ACCOUNT, "one", session_id, reason="session_replaced", revision=revision)
        assert len(writer.commands) == 1  # Previous suspend ACK is sufficient.
        assert not sessions.activity
        owner = sessions.owners[ACCOUNT]
        assert owner["blocked_reason"] == "session_replaced" and not owner["device_id"]
        assert "lease_seconds" not in owner
        await sessions.reclaim_expired()
        with pytest.raises(SessionError) as error:
            await sessions.release(ACCOUNT, "one", session_id)
        assert error.value.code == "session_replaced"
        with pytest.raises(SessionError):
            await sessions.acquire(ACCOUNT, "one", str(uuid.uuid4()))
        assert all(command["type"] != "account_resume" for command in writer.commands)
        await sessions.invalidate(ACCOUNT, "one", session_id, reason="session_replaced", revision=revision)
        await backend.close()
        restored = MobileBackend(backend.config)
        assert restored.account_sessions.status(ACCOUNT)["error_code"] == "session_replaced"
        assert not restored.account_sessions.activity
        await restored.close()
    asyncio.run(exercise())


def test_invalidate_server_owner_requires_matching_revision_and_waits_for_stop_ack(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        value = {"device_id": "one", "account": ACCOUNT, "reason": "authentication_expired", "credential_revision": revision}
        try:
            assert (await client.post("/api/mobile/session/invalidate", json=value)).status == 401
            assert (await client.post("/api/mobile/session/invalidate", headers=HEADERS, json={**value, "device_id": "unknown"})).status == 403
            assert (await client.post("/api/mobile/session/invalidate", headers=HEADERS, json={**value, "reason": ["bad"]})).status == 400
            stale = await client.post("/api/mobile/session/invalidate", headers=HEADERS, json={**value, "credential_revision": "0" * 64})
            assert stale.status == 409 and (await stale.json())["code"] == "credentials_changed"
            assert not backend.account_sessions.owners and not writer.commands
            request = asyncio.create_task(client.post("/api/mobile/session/invalidate", headers=HEADERS, json=value))
            command = await asyncio.wait_for(writer.queue.get(), 1)
            assert command["type"] == "account_suspend" and not request.done()
            stored = json.loads(backend.account_sessions.path.read_text())["accounts"][ACCOUNT]
            assert stored["blocked_reason"] == "authentication_expired" and "lease_seconds" not in stored
            await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "request_id": command["request_id"]})
            response = await request
            assert response.status == 200 and (await response.json())["state"] == "paused"
            for event in ({"type": "auth", "state": "valid"}, {"type": "ready", "state": "online"}):
                await backend.handle_event({**event, "account": ACCOUNT})
            snapshot = backend._visible_accounts(backend.devices["one"], "one")[0]
            assert snapshot["state"] == "paused" and snapshot["auth_expired"] is True
            assert snapshot["credential_revision"] == revision
            assert (await client.post("/api/mobile/session/invalidate", headers=HEADERS, json=value)).status == 200
            assert len(writer.commands) == 1
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_late_invalidate_cannot_pause_another_phone_or_new_credentials(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        session_id = await acquire(backend, writer, leased=True)
        sessions = backend.account_sessions
        for device_id, identifier in (("two", session_id), ("one", str(uuid.uuid4())), ("one", "")):
            with pytest.raises(SessionError) as error:
                await sessions.invalidate(ACCOUNT, device_id, identifier, reason="session_replaced", revision=revision)
            assert error.value.code == "session_mismatch"
        assert sessions.owners[ACCOUNT]["session_id"] == session_id
        backend.account_definitions[ACCOUNT] = credentials(http_token="renewed-http")
        with pytest.raises(SessionError) as error:
            await sessions.invalidate(ACCOUNT, "one", session_id, reason="session_replaced", revision=revision)
        assert error.value.code == "credentials_changed"
        assert sessions.owners[ACCOUNT]["session_id"] == session_id
        assert len(writer.commands) == 1
        await backend.close()
    asyncio.run(exercise())


def test_monitor_expiry_remains_blocked_after_valid_or_restart(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        await backend.handle_event({"type": "auth", "account": ACCOUNT, "state": "expired", "credential_revision": revision})
        sessions = backend.account_sessions
        assert sessions.owners[ACCOUNT]["blocked_reason"] == "authentication_expired"
        await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "error_code": "authentication_expired"})
        await sessions.invalidate(ACCOUNT, "one", "", reason="authentication_expired", revision=revision)
        await backend.handle_event({"type": "auth", "account": ACCOUNT, "state": "valid"})
        assert sessions.status(ACCOUNT)["auth_expired"] is True
        assert not writer.commands
        await backend.close()
        restored = MobileBackend(backend.config)
        assert restored.account_sessions.status(ACCOUNT)["auth_expired"] is True
        assert not restored.account_sessions.activity
        await restored.close()
    asyncio.run(exercise())


def test_server_http_maintenance_cannot_revoke_an_active_phone_session(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        session_id = await acquire(backend, writer, leased=True)
        sessions = backend.account_sessions
        await backend.handle_event({"type": "auth", "account": ACCOUNT, "state": "expired", "credential_revision": revision})
        assert sessions.owners[ACCOUNT]["session_id"] == session_id
        assert ACCOUNT in sessions.activity
        assert sessions.status(ACCOUNT)["error_code"] == "local_ownership"
        # The ordinary timed/background return still checks the current token.
        request = asyncio.create_task(sessions.release(ACCOUNT, "one", session_id))
        command = await acknowledge(backend, writer, "rejected", "authentication_expired")
        assert command["validate_credentials"] is True
        with pytest.raises(SessionError) as error:
            await request
        assert error.value.code == "authentication_expired"
        assert sessions.owners[ACCOUNT]["blocked_reason"] == "authentication_expired"
        assert not sessions.activity
        await backend.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("error_code,blocked", [("authentication_expired", True), ("credential_check_failed", False)])
def test_automatic_reclaim_validates_credentials_and_failed_check_never_resumes(tmp_path, monkeypatch, error_code, blocked):
    async def exercise():
        now = [1.0]
        monkeypatch.setattr("justcall.account_sessions.time.monotonic", lambda: now[0])
        backend, writer, _ = setup(tmp_path)
        sessions = backend.account_sessions
        await acquire(backend, writer, leased=True)
        now[0] = 182
        request = asyncio.create_task(sessions.reclaim_expired())
        command = await acknowledge(backend, writer, "rejected", error_code)
        assert command["validate_credentials"] is True
        await request
        assert ACCOUNT in sessions.owners
        assert bool(sessions.owners[ACCOUNT].get("blocked_reason")) is blocked
        assert (ACCOUNT in sessions.activity) is not blocked
        assert not sessions.released or blocked
        await backend.close()
    asyncio.run(exercise())


def test_fresh_import_clears_invalidated_owner_but_old_token_and_active_lease_do_not(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "error_code": "authentication_expired"})
        sessions = backend.account_sessions
        sessions.credentials_updated({ACCOUNT: revision})
        assert sessions.owners
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            renewed = credentials(http_token="renewed-http")
            response = await client.post("/api/mobile/accounts/import", headers=HEADERS, json={"accounts": [renewed]})
            assert response.status == 200
            assert not sessions.owners
            assert json.loads(backend.config.accounts.read_text())["accounts"][0]["http_token"] == "renewed-http"
        finally:
            await client.close()
            await backend.close()
        restored = MobileBackend(backend.config, on_accounts_saved=lambda: None)
        restored.devices = {"one": device()}
        writer = ControlWriter()
        restored.attach_monitor(writer)
        session_id = await acquire(restored, writer, leased=True)
        restored.account_sessions.credentials_updated({ACCOUNT: "different-revision"})
        assert restored.account_sessions.owners[ACCOUNT]["session_id"] == session_id
        app = web.Application()
        restored.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            response = await client.post("/api/mobile/accounts/import", headers=HEADERS, json={"accounts": [credentials(http_token="another-http")]})
            assert response.status == 409 and (await response.json())["code"] == "session_owned"
        finally:
            await client.close()
            await restored.close()
    asyncio.run(exercise())


def test_restart_after_account_write_clears_only_the_old_invalidated_revision(tmp_path):
    async def exercise():
        backend, _, _ = setup(tmp_path)
        await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "error_code": "session_replaced"})
        backend.config.accounts.write_text(json.dumps({"accounts": [credentials(http_token="renewed-http")]}))
        await backend.close()
        restored = MobileBackend(backend.config)
        assert not restored.account_sessions.owners
        await restored.close()
    asyncio.run(exercise())


def test_explicit_restore_clears_block_but_cannot_reuse_the_old_session(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        session_id = await acquire(backend, writer, leased=True)
        sessions = backend.account_sessions
        await sessions.invalidate(ACCOUNT, "one", session_id, reason="authentication_expired", revision=revision)
        request = asyncio.create_task(sessions.release(ACCOUNT, "one", session_id, explicit_restore=True))
        await acknowledge(backend, writer, "resuming")
        await request
        assert not sessions.owners
        await backend.handle_event({"type": "auth", "account": ACCOUNT, "state": "valid"})
        assert backend.accounts[ACCOUNT]["auth_expired"] is False
        with pytest.raises(SessionError) as error:
            await sessions.acquire(ACCOUNT, "one", session_id, user_initiated=True)
        assert error.value.code == "session_finished"
        await backend.close()
    asyncio.run(exercise())


def test_web_import_allows_renewal_while_invalidated_without_resuming_old_token(tmp_path):
    async def exercise():
        backend, writer, _ = setup(tmp_path)
        await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "error_code": "session_replaced"})
        admin = WebAdmin(backend.config, lambda: None, backend)
        client = TestClient(TestServer(admin.application()))
        await client.start_server()
        try:
            await client.post("/login", data={"password": backend.config.web.password})
            html = await (await client.get("/accounts")).text()
            csrf = re.search(r'name="csrf" value="([^"]+)"', html).group(1)
            response = await client.post("/accounts/import", data={"csrf": csrf, "account_json": json.dumps({"accounts": [credentials(http_token="web-renewed")]})})
            assert response.status == 200
            assert not backend.account_sessions.owners
            assert not writer.commands
        finally:
            await client.close()
            await admin.close()
            await backend.close()
    asyncio.run(exercise())


def test_expired_server_worker_is_suspended_after_its_active_call_ends(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        sessions = backend.account_sessions
        backend.calls[(0, "active")] = {"state": "connected"}
        await backend.handle_event({"type": "auth", "account": ACCOUNT, "state": "expired", "credential_revision": revision})
        await sessions.ensure_blocked_paused()
        assert not writer.commands  # Preserve the established call.
        backend.calls.clear()
        request = asyncio.create_task(sessions.ensure_blocked_paused())
        command = await acknowledge(backend, writer, "paused")
        assert command["type"] == "account_suspend"
        await request
        assert sessions.owners[ACCOUNT]["blocked_reason"] == "authentication_expired"
        await sessions.ensure_blocked_paused()
        assert len(writer.commands) == 1
        await backend.close()
    asyncio.run(exercise())


def test_failed_pause_persistence_keeps_the_existing_lease_and_sends_no_command(tmp_path):
    async def exercise():
        backend, writer, revision = setup(tmp_path)
        session_id = await acquire(backend, writer, leased=True)
        sessions = backend.account_sessions
        previous = sessions.owners[ACCOUNT]
        deadline = sessions.activity[ACCOUNT]
        saved = sessions.path.read_bytes()
        def unavailable(*_args):
            raise OSError("disk unavailable")
        sessions.save = unavailable
        with pytest.raises(OSError):
            await sessions.invalidate(ACCOUNT, "one", session_id, reason="session_replaced", revision=revision)
        assert sessions.owners[ACCOUNT] is previous
        assert sessions.activity[ACCOUNT] == deadline
        assert sessions.path.read_bytes() == saved
        assert not sessions.released and len(writer.commands) == 1
        await backend.close()
    asyncio.run(exercise())

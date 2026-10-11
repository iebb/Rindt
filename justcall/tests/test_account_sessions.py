import asyncio
import json
import re
import uuid

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.account_sessions import SessionError
from justcall.daemon import _dispatch, _reset_mobile_bridge, _NoTelegramSink
from justcall.mobile import MobileBackend
from justcall.web import WebAdmin
from test_mobile import ACCOUNT, TOKEN, Writer, configuration, device, ringing


class ControlWriter(Writer):
    def __init__(self):
        super().__init__()
        self.queue = asyncio.Queue()

    def write(self, value):
        super().write(value)
        self.queue.put_nowait(self.commands[-1])


def setup_backend(tmp_path):
    backend = MobileBackend(configuration(tmp_path))
    backend.devices = {"one": device(), "two": device()}
    writer = ControlWriter()
    backend.attach_monitor(writer)
    return backend, writer


async def acknowledge(backend, writer, state, code=""):
    command = await asyncio.wait_for(writer.queue.get(), 1)
    await backend.handle_event({
        "type": "account_control", "account": ACCOUNT, "account_index": 0,
        "state": state, "request_id": command["request_id"], "error_code": code,
    })
    return command


def test_mobile_handoff_is_authorized_and_only_returns_after_closed_ack(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        body = {"device_id": "one", "account": ACCOUNT, "session_id": str(uuid.uuid4())}
        headers = {"Authorization": "Bearer " + TOKEN}
        try:
            assert (await client.post("/api/mobile/session/acquire", json=body)).status == 401
            assert (await client.post("/api/mobile/session/acquire", headers=headers, json={**body, "device_id": "unknown"})).status == 403
            request = asyncio.create_task(client.post("/api/mobile/session/acquire", headers=headers, json=body))
            command = await asyncio.wait_for(writer.queue.get(), 1)
            assert command["type"] == "account_suspend"
            assert not request.done()
            saved = json.loads(backend.account_sessions.path.read_text())
            assert saved["accounts"][ACCOUNT]["session_id"] == body["session_id"]
            await backend.handle_event({"type": "account_control", "account": ACCOUNT, "account_index": 0, "state": "paused", "request_id": command["request_id"]})
            response = await request
            assert response.status == 200 and (await response.json())["state"] == "local"
            count = len(writer.commands)
            response = await client.post("/api/mobile/session/acquire", headers=headers, json=body)
            assert response.status == 200 and len(writer.commands) == count
            snapshot = backend._visible_accounts(backend.devices["one"], "one")[0]
            assert snapshot["state"] == "paused" and snapshot["error_code"] == "local_ownership"
            request = asyncio.create_task(client.post("/api/mobile/session/release", headers=headers, json=body))
            command = await acknowledge(backend, writer, "resuming")
            assert command["type"] == "account_resume"
            response = await request
            assert response.status == 200 and (await response.json())["state"] == "server"
            assert not backend.account_sessions.owners
            count = len(writer.commands)
            assert (await client.post("/api/mobile/session/release", headers=headers, json=body)).status == 200
            assert len(writer.commands) == count
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_acquire_serializes_devices_and_rejects_wrong_owner_or_active_calls(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        sessions = backend.account_sessions
        session = str(uuid.uuid4())
        first = asyncio.create_task(sessions.acquire(ACCOUNT, "one", session))
        await asyncio.wait_for(writer.queue.get(), 1)
        other = asyncio.create_task(sessions.acquire(ACCOUNT, "two", str(uuid.uuid4())))
        await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "request_id": writer.commands[0]["request_id"]})
        await first
        with pytest.raises(SessionError, match="另一台手机"):
            await other
        with pytest.raises(SessionError, match="只能结束"):
            await sessions.release(ACCOUNT, "two", session)
        assert len(writer.commands) == 1
        await backend.handle_event(ringing())
        with pytest.raises(SessionError, match="正在通话"):
            await sessions.release(ACCOUNT, "one", session)
        assert len(writer.commands) == 1
        await backend.close()
    asyncio.run(exercise())


def test_timeout_and_restart_keep_account_paused_until_matching_resume_ack(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        session = str(uuid.uuid4())
        backend.account_sessions.timeout = 0.01
        with pytest.raises(SessionError) as failed:
            await backend.account_sessions.acquire(ACCOUNT, "one", session)
        assert failed.value.code == "handoff_pending"
        assert ACCOUNT in json.loads(backend.account_sessions.path.read_text())["accounts"]
        await backend.close()
        restored = MobileBackend(backend.config)
        writer = ControlWriter()
        restored.attach_monitor(writer)
        assert restored.account_sessions.status(ACCOUNT)["state"] == "paused"
        acquire = asyncio.create_task(restored.account_sessions.acquire(ACCOUNT, "one", session))
        await acknowledge(restored, writer, "paused")
        await acquire
        restored.account_sessions.timeout = 0.01
        with pytest.raises(SessionError) as failed:
            await restored.account_sessions.release(ACCOUNT, "one", session)
        assert failed.value.code == "handoff_pending"
        assert ACCOUNT in json.loads(restored.account_sessions.path.read_text())["accounts"]
        # A late ACK is processed even though its original HTTP response timed out.
        await acknowledge(restored, writer, "resuming")
        assert not json.loads(restored.account_sessions.path.read_text())["accounts"]
        await restored.account_sessions.release(ACCOUNT, "one", session)
        await restored.close()
        again = MobileBackend(backend.config)
        # A lost HTTP success stays idempotent across the next daemon restart.
        await again.account_sessions.release(ACCOUNT, "one", session)
        assert not again.account_sessions.owners
        await again.close()
    asyncio.run(exercise())


def test_busy_monitor_rejection_rolls_back_intent_but_pending_pause_does_not(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        for code in ("call_in_progress", "pause_in_progress"):
            pending = asyncio.create_task(backend.account_sessions.acquire(ACCOUNT, "one", str(uuid.uuid4())))
            await acknowledge(backend, writer, "rejected", code)
            with pytest.raises(SessionError) as failed:
                await pending
            assert failed.value.status == (409 if code == "call_in_progress" else 503)
            assert bool(backend.account_sessions.owners) == (code == "pause_in_progress")
        await backend.close()
    asyncio.run(exercise())


def test_late_busy_rejection_withdraws_only_its_own_pause_intent(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        backend.account_sessions.timeout = 0.01
        with pytest.raises(SessionError, match="确认尚未完成"):
            await backend.account_sessions.acquire(ACCOUNT, "one", str(uuid.uuid4()))
        assert backend.account_sessions.owners
        await acknowledge(backend, writer, "rejected", "call_in_progress")
        assert not backend.account_sessions.owners
        assert not json.loads(backend.account_sessions.path.read_text())["accounts"]
        await backend.close()
    asyncio.run(exercise())


def test_provider_replacement_remains_paused_and_can_be_claimed_by_registered_phone(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        admin = WebAdmin(backend.config, lambda: None, backend)
        event = {"type": "account_control", "account": ACCOUNT, "account_index": 0, "state": "paused", "error_code": "session_replaced"}
        await _dispatch(event, _NoTelegramSink(), None, mobile=backend, admin=admin)
        assert backend.account_sessions.owners[ACCOUNT]["device_id"] == ""
        assert admin._runtime_account({"e164": ACCOUNT})["error_code"] == "session_replaced"
        await _reset_mobile_bridge(backend, admin)
        assert admin._runtime_account({"e164": ACCOUNT})["state"] == "paused"
        backend.attach_monitor(writer)
        queue = asyncio.Queue()
        backend.connections["one"] = (None, queue)
        await backend.handle_event({"type": "ready", "account": ACCOUNT, "account_index": 0})
        late_ready = queue.get_nowait()
        assert late_ready["type"] == "status" and late_ready["state"] == "paused"
        backend.connections.clear()
        pending = asyncio.create_task(backend.account_sessions.acquire(ACCOUNT, "one", str(uuid.uuid4()), user_initiated=True))
        await acknowledge(backend, writer, "paused")
        await pending
        assert backend.account_sessions.owners[ACCOUNT]["device_id"] == "one"
        with pytest.raises(ValueError, match="本地接管"):
            await backend.command("two", {"type": "dial_call", "account": ACCOUNT})
        await backend.close()
        await admin.close()
    asyncio.run(exercise())


def test_offline_return_without_acquire_only_resumes_unknown_ownership(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        body = {"device_id": "one", "account": ACCOUNT, "session_id": str(uuid.uuid4()), "explicit_restore": True}
        headers = {"Authorization": "Bearer " + TOKEN}
        try:
            # No persisted owner: the server may already be in a new call.
            await backend.handle_event(ringing())
            response = await client.post("/api/mobile/session/release", headers=headers, json=body)
            assert response.status == 200 and not writer.commands
            assert (0, "call-1") in backend.calls
            await backend.handle_event({**ringing(), "state": "ended"})
            await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "error_code": "session_replaced"})
            assert (await client.post("/api/mobile/session/release", headers=headers, json={**body, "device_id": "unknown"})).status == 403
            request = asyncio.create_task(client.post("/api/mobile/session/release", headers=headers, json=body))
            command = await acknowledge(backend, writer, "resuming")
            assert command["type"] == "account_resume"
            assert (await request).status == 200
            other = asyncio.create_task(backend.account_sessions.acquire(ACCOUNT, "two", str(uuid.uuid4())))
            await acknowledge(backend, writer, "paused")
            await other
            response = await client.post("/api/mobile/session/release", headers=headers, json=body)
            assert response.status == 409 and (await response.json())["code"] == "session_mismatch"
            assert backend.account_sessions.owners[ACCOUNT]["device_id"] == "two"
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_web_recovery_is_csrf_protected_and_pause_blocks_reload_without_changing_drafts(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "error_code": "session_replaced"})
        admin = WebAdmin(backend.config, lambda: None, backend)
        client = TestClient(TestServer(admin.application()))
        await client.start_server()
        try:
            await client.post("/login", data={"password": "synthetic-password"})
            html = await (await client.get("/accounts")).text()
            csrf = re.search(r'name="csrf" value="([^"]+)"', html).group(1)
            assert "恢复服务器接听" in html and 'data-account-resume' in html
            before = backend.config.accounts.read_bytes()
            delete = {"csrf": csrf, "account_key": ACCOUNT, "action": "delete", "confirm": "delete"}
            assert (await client.post("/accounts/update", data=delete)).status == 400
            assert backend.config.accounts.read_bytes() == before
            assert (await client.post("/accounts/update", data={**delete, "action": "resume", "csrf": "wrong"})).status == 403
            resume = {"csrf": csrf, "account_key": ACCOUNT, "action": "resume"}
            first = await client.post("/accounts/update", data=resume)
            confirmation = await first.text()
            assert first.status == 200 and "确认手机已结束通话" in confirmation
            assert 'name="confirm" value="resume"' in confirmation and "确认恢复" in confirmation
            assert not writer.commands and backend.account_sessions.owners
            first = await client.post("/accounts/update", data=resume, headers={"Accept": "application/json"})
            assert first.status == 409 and (await first.json())["code"] == "confirmation_required"
            assert not writer.commands
            assert (await client.post("/accounts/update", data={**resume, "csrf": "wrong", "confirm": "resume"})).status == 403
            request = asyncio.create_task(client.post("/accounts/update", data={**resume, "confirm": "resume"}, headers={"Accept": "application/json"}))
            command = await acknowledge(backend, writer, "resuming")
            assert command["type"] == "account_resume"
            response = await request
            assert response.status == 200 and "正在恢复" in (await response.json())["message"]
            assert backend.config.accounts.read_bytes() == before
            assert not backend.account_sessions.owners
        finally:
            await client.close()
            await backend.close()
            await admin.close()
    asyncio.run(exercise())


def test_reception_recovery_is_private_to_original_device_after_restart(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        session_id = str(uuid.uuid4())
        acquire = asyncio.create_task(backend.account_sessions.acquire(ACCOUNT, "one", session_id))
        await acknowledge(backend, writer, "paused")
        await acquire
        backend._save_devices()
        await backend.close()

        restored = MobileBackend(backend.config)
        writer = ControlWriter()
        restored.attach_monitor(writer)
        app = web.Application()
        restored.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        headers = {"Authorization": "Bearer " + TOKEN}
        sockets = {}

        def check(value, device_id):
            assert value["reception_owner"] == ("this_device" if device_id == "one" else "other_device")
            if device_id == "one":
                assert value["restore_session_id"] == session_id
            else:
                assert "restore_session_id" not in value
                assert session_id not in json.dumps(value)

        try:
            for device_id in ("one", "two"):
                registration = await client.post("/api/mobile/register", headers=headers, json={"device_id": device_id, **device()})
                assert registration.status == 200
                check((await registration.json())["accounts"][0], device_id)
                listing = await client.get("/api/mobile/accounts", headers=headers, params={"device_id": device_id})
                check((await listing.json())["accounts"][0], device_id)
                sockets[device_id] = await client.ws_connect("/api/mobile/ws?device_id=" + device_id, headers=headers)
                snapshot = await sockets[device_id].receive_json()
                check(snapshot["accounts"][0], device_id)
            # Even knowledge of the UUID cannot release another device's session.
            response = await client.post("/api/mobile/session/release", headers=headers, json={"device_id": "two", "account": ACCOUNT, "session_id": session_id})
            assert response.status == 409 and not writer.commands
            for kind in ("ready", "status", "account_control"):
                await restored.handle_event({"type": kind, "account": ACCOUNT, "account_index": 0, "state": "paused"})
                for device_id, ws in sockets.items():
                    check(await asyncio.wait_for(ws.receive_json(), 1), device_id)
            request = asyncio.create_task(client.post("/api/mobile/session/release", headers=headers, json={"device_id": "one", "account": ACCOUNT, "session_id": session_id}))
            await acknowledge(restored, writer, "resuming")
            assert (await request).status == 200
            for device_id, ws in sockets.items():
                event = await asyncio.wait_for(ws.receive_json(), 1)
                assert event["reception_owner"] == "server"
                assert "restore_session_id" not in event
                listing = await client.get("/api/mobile/accounts", headers=headers, params={"device_id": device_id})
                account = (await listing.json())["accounts"][0]
                assert account["reception_owner"] == "server" and "restore_session_id" not in account
            assert all("restore_session_id" not in state for state in restored.accounts.values())
            assert session_id not in json.dumps(restored.status())
        finally:
            for ws in sockets.values():
                await ws.close()
            await client.close()
            await restored.close()
    asyncio.run(exercise())


def test_unknown_reception_owner_exposes_no_session_and_resolves_for_all_devices(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        queues = {device_id: asyncio.Queue() for device_id in backend.devices}
        backend.connections = {device_id: (None, queue) for device_id, queue in queues.items()}
        try:
            await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "paused", "error_code": "session_replaced"})
            for device_id, queue in queues.items():
                event = queue.get_nowait()
                assert event["reception_owner"] == "unknown" and "restore_session_id" not in event
                snapshot = backend._visible_accounts(backend.devices[device_id], device_id)[0]
                assert snapshot["reception_owner"] == "unknown" and "restore_session_id" not in snapshot
            release = asyncio.create_task(backend.account_sessions.release(ACCOUNT, "one", str(uuid.uuid4()), explicit_restore=True))
            await acknowledge(backend, writer, "resuming")
            await release
            for queue in queues.values():
                event = queue.get_nowait()
                assert event["reception_owner"] == "server" and "restore_session_id" not in event
            # A copied/old event must never retain a previous recipient's ID.
            stale = {"type": "status", "account": ACCOUNT, "restore_session_id": "stale-id", "reception_owner": "this_device"}
            for device_id in backend.devices:
                delivered = backend._for_device(stale, device_id)
                assert delivered["reception_owner"] == "server" and "restore_session_id" not in delivered
        finally:
            backend.connections.clear()
            await backend.close()
    asyncio.run(exercise())


def test_outgoing_lease_idle_poll_does_not_extend_and_old_clients_do_not_expire(tmp_path, monkeypatch):
    async def exercise():
        clock = [100.0]
        monkeypatch.setattr("justcall.account_sessions.time.monotonic", lambda: clock[0])
        backend, writer = setup_backend(tmp_path)
        sessions = backend.account_sessions
        session_id = str(uuid.uuid4())
        task = asyncio.create_task(sessions.acquire(ACCOUNT, "one", session_id))
        await acknowledge(backend, writer, "paused")
        await task
        clock[0] += 1000
        await sessions.reclaim_expired()
        assert len(writer.commands) == 1  # Legacy phones require an explicit return.
        await sessions.acquire(ACCOUNT, "one", session_id, leased=True)
        sessions.report_activity(ACCOUNT, "one", session_id, active=False)
        deadline = sessions.activity[ACCOUNT][0]
        clock[0] = deadline - 1
        sessions.report_activity(ACCOUNT, "one", session_id, active=False)
        assert sessions.activity[ACCOUNT][0] == deadline
        await sessions.reclaim_expired()
        assert len(writer.commands) == 1
        clock[0] = deadline
        task = asyncio.create_task(sessions.reclaim_expired())
        command = await acknowledge(backend, writer, "resuming")
        assert command["type"] == "account_resume"
        await task
        assert not sessions.owners and not sessions.activity
        with pytest.raises(SessionError) as error:
            sessions.report_activity(ACCOUNT, "one", session_id, active=True)
        assert error.value.code == "session_mismatch"
        with pytest.raises(SessionError) as error:
            await sessions.acquire(ACCOUNT, "one", session_id, leased=True)
        assert error.value.code == "session_finished"
        await backend.close()
    asyncio.run(exercise())


def test_live_call_lease_is_preserved_then_idle_gets_full_grace(tmp_path, monkeypatch):
    async def exercise():
        clock = [100.0]
        monkeypatch.setattr("justcall.account_sessions.time.monotonic", lambda: clock[0])
        backend, writer = setup_backend(tmp_path)
        sessions = backend.account_sessions
        session_id = str(uuid.uuid4())
        task = asyncio.create_task(sessions.acquire(ACCOUNT, "one", session_id, leased=True))
        await acknowledge(backend, writer, "paused")
        await task
        for now in (250, 400, 550, 700):
            clock[0] = now
            sessions.report_activity(ACCOUNT, "one", session_id, active=True)
            await sessions.reclaim_expired()
            assert len(writer.commands) == 1
            assert sessions.activity[ACCOUNT] == (now + 180, True)
        clock[0] = 710
        sessions.report_activity(ACCOUNT, "one", session_id, active=False)
        assert sessions.activity[ACCOUNT] == (890, False)
        clock[0] = 889
        await sessions.reclaim_expired()
        assert len(writer.commands) == 1
        clock[0] = 890
        task = asyncio.create_task(sessions.reclaim_expired())
        command = await asyncio.wait_for(writer.queue.get(), 1)
        with pytest.raises(SessionError):
            sessions.report_activity(ACCOUNT, "one", session_id, active=True)
        await backend.handle_event({"type": "account_control", "account": ACCOUNT, "state": "resuming", "request_id": command["request_id"]})
        await task
        assert not sessions.owners
        await backend.close()
    asyncio.run(exercise())


def test_lease_activity_requires_exact_owner_and_busy_server_blocks_reclaim(tmp_path, monkeypatch):
    async def exercise():
        clock = [100.0]
        monkeypatch.setattr("justcall.account_sessions.time.monotonic", lambda: clock[0])
        backend, writer = setup_backend(tmp_path)
        sessions = backend.account_sessions
        session_id = str(uuid.uuid4())
        task = asyncio.create_task(sessions.acquire(ACCOUNT, "one", session_id, leased=True))
        await acknowledge(backend, writer, "paused")
        await task
        for device_id, identifier in (("two", session_id), ("one", str(uuid.uuid4()))):
            with pytest.raises(SessionError):
                sessions.report_activity(ACCOUNT, device_id, identifier, active=True)
        assert sessions.activity[ACCOUNT] == (280, None)
        backend.calls[(0, "call-on-server")] = {"state": "connected"}
        clock[0] = 400
        await sessions.reclaim_expired()
        assert len(writer.commands) == 1
        backend.calls.clear()
        task = asyncio.create_task(sessions.reclaim_expired())
        await acknowledge(backend, writer, "resuming")
        await task
        await backend.close()
    asyncio.run(exercise())


def test_mobile_lease_negotiates_capability_and_validates_activity(tmp_path):
    async def exercise():
        backend, writer = setup_backend(tmp_path)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        body = {"device_id": "one", "account": ACCOUNT, "session_id": str(uuid.uuid4()), "lease_seconds": 180}
        headers = {"Authorization": "Bearer " + TOKEN}
        try:
            request = asyncio.create_task(client.post("/api/mobile/session/acquire", headers=headers, json=body))
            await acknowledge(backend, writer, "paused")
            assert (await (await request).json())["lease_seconds"] == 180
            assert (await client.post("/api/mobile/session/activity", json={**body, "active": True})).status == 401
            assert (await client.post("/api/mobile/session/activity", headers=headers, json=body)).status == 400
            assert (await client.post("/api/mobile/session/activity", headers=headers, json={**body, "active": "false"})).status == 400
            assert (await client.post("/api/mobile/session/activity", headers=headers, json={**body, "device_id": "two", "active": True})).status == 409
            response = await client.post("/api/mobile/session/activity", headers=headers, json={**body, "active": True})
            assert response.status == 200 and (await response.json())["state"] == "local"
            assert backend.account_sessions.activity[ACCOUNT][1] is True
            saved = json.loads(backend.account_sessions.path.read_text())
            assert saved["accounts"][ACCOUNT]["lease_seconds"] == 180
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_new_ready_window_renews_grace_but_repeated_poll_does_not(tmp_path, monkeypatch):
    async def exercise():
        clock = [100.0]
        monkeypatch.setattr("justcall.account_sessions.time.monotonic", lambda: clock[0])
        backend, writer = setup_backend(tmp_path)
        sessions = backend.account_sessions
        session_id = str(uuid.uuid4())
        task = asyncio.create_task(sessions.acquire(ACCOUNT, "one", session_id, leased=True))
        await acknowledge(backend, writer, "paused")
        await task
        clock[0] = 190  # Provider connection itself took time.
        ready_id = str(uuid.uuid4())
        sessions.report_activity(ACCOUNT, "one", session_id, active=False, ready_id=ready_id)
        assert sessions.activity[ACCOUNT] == (370, False)
        clock[0] = 250
        sessions.report_activity(ACCOUNT, "one", session_id, active=False, ready_id=ready_id)
        assert sessions.activity[ACCOUNT] == (370, False)
        sessions.report_activity(ACCOUNT, "one", session_id, active=False, ready_id=str(uuid.uuid4()))
        assert sessions.activity[ACCOUNT] == (430, False)
        assert len(writer.commands) == 1
        await backend.close()
    asyncio.run(exercise())

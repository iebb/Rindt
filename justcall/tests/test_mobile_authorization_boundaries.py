import asyncio
import re
import uuid

import pytest
from aiohttp import WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

from justcall.accounts import credential_revision
from justcall.mobile import MobileBackend
from justcall.web import WebAdmin
from test_mobile import ACCOUNT, Writer, configuration, device

KEY = "rindt_" + "x" * 43
OTHER_KEY = "rindt_" + "y" * 43


def provision(backend):
    backend.account_definitions[ACCOUNT]["http_token"] = "synthetic-account-token"
    backend.devices["phone"] = {**device(), "key_hash": backend._key_hash(KEY),
                                "approved": True, "allowed_accounts": [ACCOUNT]}


@pytest.mark.parametrize("operation", ["acquire", "release", "invalidate"])
@pytest.mark.parametrize("change", ["revoke", "unlink", "reload"])
def test_waiting_account_operation_rechecks_authority_after_lock(tmp_path, monkeypatch, operation, change):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        provision(backend)
        writer = Writer()
        backend.attach_monitor(writer)
        backend.account_sessions.timeout = 0.01
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        lock = backend.account_sessions.locks.setdefault(ACCOUNT, asyncio.Lock())
        await lock.acquire()
        waiting = asyncio.Event()
        method = getattr(backend.account_sessions, operation)
        async def delayed(*args, **kwargs):
            waiting.set()
            return await method(*args, **kwargs)
        monkeypatch.setattr(backend.account_sessions, operation, delayed)
        body = {"device_id": "phone", "account": ACCOUNT,
                "session_id": str(uuid.uuid4()), "user_initiated": True,
                "reason": "session_replaced", "explicit_restore": True,
                "credential_revision": credential_revision(backend.account_definitions[ACCOUNT])}
        if operation == "invalidate":
            body["session_id"] = ""
        pending = asyncio.create_task(client.post("/api/mobile/session/" + operation,
            headers={"Authorization": "Bearer " + KEY}, json=body))
        try:
            await asyncio.wait_for(waiting.wait(), 1)
            if change == "revoke":
                await backend.revoke_device("phone")
            elif change == "unlink":
                backend.link_device(KEY, [])
            else:
                backend.reloading = True
            lock.release()
            response = await asyncio.wait_for(pending, 1)
            assert response.status == {"revoke": 401, "unlink": 403, "reload": 503}[change]
            if change == "reload":
                assert (await response.json())["code"] == "reloading"
            assert not backend.account_sessions.owners
            assert not writer.commands
        finally:
            if lock.locked():
                lock.release()
            await asyncio.gather(pending, return_exceptions=True)
            await client.close()
            await backend.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("change", ["revoke", "reuse_id", "reload"])
def test_websocket_upgrade_cannot_outlive_device_authorization(tmp_path, monkeypatch, change):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        provision(backend)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        started, release = asyncio.Event(), asyncio.Event()
        prepared = set()
        original = web.WebSocketResponse.prepare
        async def delayed(socket, request):
            response = await original(socket, request)
            if request.headers.get("X-Test-Handshake") and socket not in prepared:
                prepared.add(socket)
                started.set()
                await release.wait()
            return response
        monkeypatch.setattr(web.WebSocketResponse, "prepare", delayed)
        socket = await client.ws_connect("/api/mobile/ws?device_id=phone", headers={
            "Authorization": "Bearer " + KEY, "X-Test-Handshake": "slow"})
        try:
            await asyncio.wait_for(started.wait(), 1)
            if change == "reload":
                backend.reloading = True
            else:
                await backend.revoke_device("phone")
                if change == "reuse_id":
                    response = await client.post("/api/mobile/device-token", headers={
                        "Authorization": "Bearer " + OTHER_KEY},
                        json={"device_id": "phone", "environment": "production"})
                    assert response.status == 200
                    backend.link_device(OTHER_KEY, [ACCOUNT])
            release.set()
            frame = await socket.receive(timeout=1)
            assert frame.type == WSMsgType.CLOSE
            assert frame.data == (1012 if change == "reload" else 1008)
            assert "phone" not in backend.connections
        finally:
            release.set()
            await socket.close()
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_failed_unregister_persistence_does_not_revoke_live_device(tmp_path, monkeypatch):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        provision(backend)
        backend._save_devices()
        original = backend.config.mobile.devices.read_bytes()
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        def unavailable():
            raise OSError("storage unavailable")
        monkeypatch.setattr(backend, "_save_devices", unavailable)
        try:
            response = await client.delete("/api/mobile/register", headers={
                "Authorization": "Bearer " + KEY}, json={"device_id": "phone"})
            assert response.status == 500
            assert backend.config.mobile.devices.read_bytes() == original
            assert "phone" in backend.devices
            response = await client.get("/api/mobile/bootstrap", headers={"Authorization": "Bearer " + KEY})
            assert response.status == 200
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_unregister_revokes_before_hangup_and_preserves_a_replacement_registration(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        provision(backend)
        started, release = asyncio.Event(), asyncio.Event()
        class PausedWriter(Writer):
            async def drain(self):
                if self.commands[-1].get("call_id") == "old-call":
                    started.set()
                    await release.wait()
        class Socket:
            closed = False
            async def close(self, **_kwargs):
                self.closed = True
        old_socket, replacement = Socket(), Socket()
        backend.connections["phone"] = (old_socket, asyncio.Queue())
        backend.owners[(0, "old-call")] = "phone"
        backend.outgoing[(0, "old-request")] = "phone"
        writer = PausedWriter()
        backend.attach_monitor(writer)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        pending = asyncio.create_task(client.delete("/api/mobile/register", headers={
            "Authorization": "Bearer " + KEY}, json={"device_id": "phone"}))
        try:
            await asyncio.wait_for(started.wait(), 1)
            response = await client.post("/api/mobile/session/acquire", headers={
                "Authorization": "Bearer " + KEY}, json={"device_id": "phone",
                "account": ACCOUNT, "session_id": str(uuid.uuid4())})
            assert response.status == 401
            # The provider's ended event can arrive before its writer drains.
            backend.owners.clear()
            response = await client.post("/api/mobile/device-token", headers={
                "Authorization": "Bearer " + OTHER_KEY},
                json={"device_id": "phone", "environment": "production"})
            assert response.status == 200
            backend.outgoing.clear()
            backend.link_device(OTHER_KEY, [ACCOUNT])
            backend.connections["phone"] = (replacement, asyncio.Queue())
            backend.outgoing[(0, "new-request")] = "phone"
            release.set()
            assert (await asyncio.wait_for(pending, 1)).status == 200
            assert backend.devices["phone"]["key_hash"] == backend._key_hash(OTHER_KEY)
            assert old_socket.closed and not replacement.closed
            assert backend.connections["phone"][0] is replacement
            assert "new-request" not in {command.get("request_id") for command in writer.commands}
            assert (0, "new-request") in backend.outgoing
        finally:
            release.set()
            await asyncio.gather(pending, return_exceptions=True)
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_unregister_rechecks_reload_after_a_slow_request_body(tmp_path, monkeypatch):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        provision(backend)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        started, release = asyncio.Event(), asyncio.Event()
        original = web.Request.json
        async def delayed(request, *args, **kwargs):
            value = await original(request, *args, **kwargs)
            started.set()
            await release.wait()
            return value
        monkeypatch.setattr(web.Request, "json", delayed)
        pending = asyncio.create_task(client.delete("/api/mobile/register", headers={
            "Authorization": "Bearer " + KEY}, json={"device_id": "phone"}))
        try:
            await asyncio.wait_for(started.wait(), 1)
            backend.reloading = True
            release.set()
            response = await asyncio.wait_for(pending, 1)
            assert response.status == 503
            assert (await response.json())["code"] == "reloading"
            assert "phone" in backend.devices
        finally:
            release.set()
            await asyncio.gather(pending, return_exceptions=True)
            await client.close()
            await backend.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("replacement", [False, True])
def test_queued_monitor_write_cannot_move_to_a_new_connection(tmp_path, replacement):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        started = asyncio.Event()
        class OriginalWriter(Writer):
            def is_closing(self):
                started.set()
                return False
        original, new = OriginalWriter(), Writer()
        backend.attach_monitor(original)
        await backend.writer_lock.acquire()
        pending = asyncio.create_task(backend._write({"type": "account_resume", "account_index": 0}))
        try:
            await asyncio.wait_for(started.wait(), 1)
            if replacement:
                backend.attach_monitor(new)
            else:
                backend.writer = None
            backend.writer_lock.release()
            with pytest.raises(RuntimeError):
                await asyncio.wait_for(pending, 1)
            assert not original.commands and not new.commands
        finally:
            if backend.writer_lock.locked():
                backend.writer_lock.release()
            await asyncio.gather(pending, return_exceptions=True)
            await backend.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("change", ["logout", "reload"])
def test_waiting_admin_restore_rechecks_session_and_runtime(tmp_path, monkeypatch, change):
    async def exercise():
        config = configuration(tmp_path)
        backend = MobileBackend(config)
        record = {"device_id": "", "session_id": "", "blocked_reason": "session_replaced"}
        backend.account_sessions.owners[ACCOUNT] = record
        writer = Writer()
        backend.attach_monitor(writer)
        backend.account_sessions.timeout = 0.01
        admin = WebAdmin(config, lambda: None, mobile=backend)
        client = TestClient(TestServer(admin.application()))
        await client.start_server()
        await client.post("/login", data={"password": config.web.password})
        page = await (await client.get("/accounts")).text()
        csrf = re.search(r'name="csrf" value="([^"]+)"', page).group(1)
        lock = backend.account_sessions.locks.setdefault(ACCOUNT, asyncio.Lock())
        await lock.acquire()
        waiting = asyncio.Event()
        original = backend.account_sessions.release
        async def delayed(*args, **kwargs):
            waiting.set()
            return await original(*args, **kwargs)
        monkeypatch.setattr(backend.account_sessions, "release", delayed)
        pending = asyncio.create_task(client.post("/accounts/update", headers={"Accept": "application/json"},
            data={"csrf": csrf, "index": "0", "action": "resume", "confirm": "resume"}))
        try:
            await asyncio.wait_for(waiting.wait(), 1)
            if change == "logout":
                assert (await client.post("/logout", data={"csrf": csrf}, allow_redirects=False)).status == 303
            else:
                backend.reloading = True
            lock.release()
            response = await asyncio.wait_for(pending, 1)
            assert response.status == (403 if change == "logout" else 400)
            if change == "reload":
                assert "服务正在更新" in (await response.json())["error"]
            assert backend.account_sessions.owners[ACCOUNT] is record
            assert not writer.commands
        finally:
            if lock.locked():
                lock.release()
            await asyncio.gather(pending, return_exceptions=True)
            await client.close()
            await admin.close()
            await backend.close()
    asyncio.run(exercise())

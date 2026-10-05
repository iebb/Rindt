import asyncio
import contextlib
import json
import re

import pytest
from aiohttp.test_utils import TestClient, TestServer

from justcall import daemon
from justcall.config import validate_runtime
from justcall.mobile import MobileBackend
from justcall.web import WebAdmin
from test_mobile import ACCOUNT, TOKEN, Writer, configuration, device
from test_mobile_accounts import credentials


HEADERS = {"Authorization": "Bearer " + TOKEN}


@pytest.mark.parametrize("document", [None, {"accounts": []}, []])
def test_empty_server_waits_for_upload_without_runtime_assets(tmp_path, document):
    config = configuration(tmp_path)
    if document is None:
        config.accounts.unlink()
    else:
        config.accounts.write_text(json.dumps(document))
    config.monitor.unlink()
    config.ca.unlink()
    validate_runtime(config)
    config.accounts.write_text(json.dumps({"accounts": [credentials()]}))
    with pytest.raises(ValueError, match="monitor binary not found"):
        validate_runtime(config)
    config.accounts.write_text("invalid JSON")
    with pytest.raises(ValueError, match="无法读取账户文件"):
        validate_runtime(config)


@pytest.mark.parametrize("initial_document", [None, {"accounts": []}])
def test_zero_to_one_to_zero_to_one_keeps_mobile_setup_available(tmp_path, monkeypatch, initial_document):
    async def exercise():
        config = configuration(tmp_path)
        if initial_document is None:
            config.accounts.unlink()
        else:
            config.accounts.write_text(json.dumps(initial_document))
        starts = asyncio.Queue()
        monitor_starts = asyncio.Queue()
        processes = []
        clients = []

        class TestAdmin(WebAdmin):
            async def start(self):
                self.client = TestClient(TestServer(self.application()))
                clients.append(self.client)
                await self.client.start_server()
                starts.put_nowait(self)

            async def close(self):
                # The real daemon closes its listener, not the remote client's
                # session while that client is still receiving the upload result.
                await self.client.server.close()
                await super().close()

        class Monitor:
            def __init__(self):
                self.stdin = Writer()
                self.stdout = asyncio.StreamReader()
                self.stderr = asyncio.StreamReader()
                self.returncode = None
                self.stopped = asyncio.Event()
                self.stdout.feed_data(json.dumps({"type": "ready", "account_index": 0, "account": ACCOUNT}).encode() + b"\n")

            def terminate(self):
                self.returncode = 0
                self.stdout.feed_eof()
                self.stderr.feed_eof()
                self.stopped.set()

            async def wait(self):
                await self.stopped.wait()
                return self.returncode

        async def create_monitor(*_args, **_kwargs):
            process = Monitor()
            processes.append(process)
            monitor_starts.put_nowait(process)
            return process

        monkeypatch.setattr(daemon, "WebAdmin", TestAdmin)
        monkeypatch.setattr(daemon.asyncio, "create_subprocess_exec", create_monitor)
        task = asyncio.create_task(daemon.serve(config.path))

        async def empty_server(admin):
            client = admin.client
            assert (await client.get("/api/mobile/bootstrap")).status == 401
            response = await client.get("/api/mobile/bootstrap", headers=HEADERS)
            assert response.status == 200
            assert await response.json() == {"accounts": []}
            response = await client.post("/api/mobile/register", headers=HEADERS, json={
                "device_id": "phone", **device(), "accounts": [],
            })
            assert response.status == 200
            assert (await response.json())["accounts"] == []
            ws = await client.ws_connect("/api/mobile/ws?device_id=phone", headers=HEADERS)
            assert await ws.receive_json() == {"type": "snapshot", "accounts": [], "calls": [], "incoming_accounts": []}
            await ws.close()
            assert admin.mobile.writer is None
            assert not admin.mobile.reloading
            await client.post("/login", data={"password": config.web.password})
            page = await (await client.get("/accounts")).text()
            assert "暂无账户" in page
            assert "无法读取账户文件" not in page
            assert "没有有效账户" not in page
            assert "通话桥接已停止" not in await (await client.get("/")).text()

        try:
            admin = await asyncio.wait_for(starts.get(), 2)
            await empty_server(admin)
            assert processes == []
            response = await admin.client.post("/api/mobile/accounts/import", headers=HEADERS, json={"accounts": [credentials()]})
            assert response.status == 200
            assert (await response.json())["accounts"][0]["http_token"] == credentials()["http_token"]
            admin = await asyncio.wait_for(starts.get(), 2)
            first = await asyncio.wait_for(monitor_starts.get(), 2)
            assert len(processes) == 1
            response = await admin.client.post("/api/mobile/register", headers=HEADERS, json={"device_id": "phone", **device()})
            assert response.status == 200
            assert (await response.json())["accounts"][0]["account"] == ACCOUNT
            ws = await admin.client.ws_connect("/api/mobile/ws?device_id=phone", headers=HEADERS)
            assert (await ws.receive_json())["accounts"][0]["state"] == "online"
            await ws.close()
            await admin.client.post("/login", data={"password": config.web.password})
            page = await (await admin.client.get("/accounts")).text()
            csrf = re.search(r'name="csrf" value="([^"]+)"', page).group(1)
            deletion = {"csrf": csrf, "index": "0", "action": "delete", "confirm": "delete"}
            admin.calls_active = lambda: True
            blocked = await admin.client.post("/accounts/update", data=deletion)
            assert blocked.status == 400
            assert json.loads(config.accounts.read_text())["accounts"]
            assert not admin.reloading
            admin.calls_active = lambda: False
            response = await admin.client.post("/accounts/update", data=deletion)
            assert response.status == 200
            assert "账户已删除" in await response.text()
            assert json.loads(config.accounts.read_text())["accounts"] == []
            admin = await asyncio.wait_for(starts.get(), 2)
            assert first.stopped.is_set()
            # A phone still holding the deleted number can reconnect repeatedly,
            # including after another server restart, and receives an empty list.
            for _ in range(2):
                response = await admin.client.post("/api/mobile/register", headers=HEADERS, json={"device_id": "phone", **device()})
                assert response.status == 200
                assert (await response.json())["accounts"] == []
            recovered = MobileBackend(config)
            assert recovered.devices["phone"]["accounts"] == [ACCOUNT]
            assert recovered._visible_accounts(recovered.devices["phone"], "phone") == []
            assert recovered.status()["devices"][0]["accounts"] == []
            await recovered.close()
            unknown = await admin.client.post("/api/mobile/register", headers=HEADERS, json={"device_id": "new-phone", **device()})
            assert unknown.status == 400
            await empty_server(admin)
            assert len(processes) == 1
            response = await admin.client.post("/api/mobile/accounts/import", headers=HEADERS, json={"accounts": [credentials()]})
            assert response.status == 200
            await response.read()
            await asyncio.wait_for(starts.get(), 2)
            await asyncio.wait_for(monitor_starts.get(), 2)
            assert len(processes) == 2
        finally:
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await task
            for client in clients:
                await client.close()
        assert all(process.stopped.is_set() for process in processes)

    asyncio.run(exercise())

import asyncio
import json
from types import SimpleNamespace

from aiohttp import WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

import justcall.mobile as mobile_module
from justcall.mobile import MobileBackend
from test_mobile import ACCOUNT, TOKEN, Writer, configuration, device


def test_pending_dial_prevents_subscription_removal_but_can_still_be_cancelled(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        backend.devices = {"one": device()}
        writer = Writer()
        backend.attach_monitor(writer)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            await backend.command("one", {"type": "dial_call", "account": ACCOUNT, "number": "+123456789", "request_id": "pending"})
            assert not backend.owners
            response = await client.post("/api/mobile/register", headers={"Authorization": "Bearer " + TOKEN}, json={"device_id": "one", **device(), "accounts": []})
            assert response.status == 409
            assert (await response.json())["code"] == "call_in_progress"
            assert backend.devices["one"]["accounts"] == [ACCOUNT]
            await backend.command("one", {"type": "hangup_call", "account": ACCOUNT, "request_id": "pending"})
            assert writer.commands[-1]["type"] == "hangup_call"
            assert writer.commands[-1]["request_id"] == "pending"
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_replaced_websocket_cannot_execute_a_queued_command(tmp_path, monkeypatch):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        backend.devices = {"one": device()}
        writer = Writer()
        backend.attach_monitor(writer)
        replacement = object()

        class OldSocket:
            delivered = False

            async def prepare(self, _request):
                pass

            async def send_json(self, _value):
                pass

            def __aiter__(self):
                return self

            async def __anext__(self):
                if self.delivered:
                    raise StopAsyncIteration
                self.delivered = True
                # A frame already buffered on the old connection is delivered
                # after the new connection becomes authoritative for this phone.
                backend.connections["one"] = (replacement, asyncio.Queue())
                return SimpleNamespace(type=WSMsgType.TEXT, data=json.dumps({
                    "type": "dial_call", "account": ACCOUNT,
                    "number": "+123456789", "request_id": "stale",
                }))

        old = OldSocket()
        monkeypatch.setattr(mobile_module.web, "WebSocketResponse", lambda **_options: old)
        request = SimpleNamespace(headers={"Authorization": "Bearer " + TOKEN}, query={"device_id": "one"})
        await asyncio.wait_for(backend.websocket(request), 1)
        assert backend.connections["one"][0] is replacement
        assert not writer.commands
        assert not backend.outgoing
        assert not backend.disconnects
        backend.connections.clear()
        await backend.close()
    asyncio.run(exercise())

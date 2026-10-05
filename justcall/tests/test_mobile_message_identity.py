import asyncio
import sqlite3

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.mobile import MobileBackend
from test_mobile import ACCOUNT, TOKEN, configuration, device


def test_message_key_is_forwarded_to_ws_push_and_history_without_requiring_db_migration(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        backend.devices = {"phone": device()}
        pushed = []
        backend._push = lambda _, __, payload, **kwargs: pushed.append(payload)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        headers = {"Authorization": "Bearer " + TOKEN}
        database = backend.config.session.parent / "events.sqlite3"
        database.parent.mkdir(parents=True, exist_ok=True)
        with sqlite3.connect(database) as connection:
            connection.execute("CREATE TABLE messages(event_id TEXT, account_index INTEGER, account TEXT, sender TEXT, text TEXT, received_at TEXT)")
            connection.execute("INSERT INTO messages VALUES(?,0,?,'10086','old-history','now')", ("old-event", ACCOUNT))
        try:
            response = await client.get("/api/mobile/messages", headers=headers, params={"device_id": "phone", "account": ACCOUNT})
            old = (await response.json())["messages"]
            assert old[0]["text"] == "old-history" and "message_key" not in old[0]
            with sqlite3.connect(database) as connection:
                connection.execute("ALTER TABLE messages ADD COLUMN message_key TEXT")
                connection.execute("UPDATE messages SET message_key='v1:stable-test-key'")
            response = await client.get("/api/mobile/messages", headers=headers, params={"device_id": "phone", "account": ACCOUNT})
            assert (await response.json())["messages"][0]["message_key"] == "v1:stable-test-key"
            ws = await client.ws_connect("/api/mobile/ws?device_id=phone", headers=headers)
            await ws.receive_json()
            event = {"type": "sms", "account": ACCOUNT, "account_index": 0, "sender": "10086", "text": "live-message", "event_id": "new-event", "message_key": "v1:stable-test-key"}
            await backend.handle_event(event)
            assert (await ws.receive_json())["message_key"] == "v1:stable-test-key"
            assert pushed[-1]["message_key"] == "v1:stable-test-key"
            assert pushed[-1]["event_id"] == "new-event"
            del event["message_key"]
            await backend.handle_event(event)
            assert "message_key" not in pushed[-1]
            await ws.close()
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())

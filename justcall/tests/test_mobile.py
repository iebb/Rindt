import asyncio
import base64
import dataclasses
import json

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config, validate_runtime, validate_mobile
from justcall.daemon import DeliveryStore, _dispatch
from justcall.mobile import MobileBackend


ACCOUNT = "+8613800000001"
TOKEN = "synthetic-pairing-token-123456"


def configuration(tmp_path):
    (tmp_path / "accounts.json").write_text(json.dumps({"accounts": [{"mobile": "13800000001", "country_code": "86"}]}))
    (tmp_path / "monitor").touch()
    (tmp_path / "ca.pem").touch()
    (tmp_path / "config.toml").write_text('''[jochen]
accounts="accounts.json"
monitor="monitor"
ca="ca.pem"
[web]
password="synthetic-password"
[mobile]
enabled=true
api_token="synthetic-pairing-token-123456"
[notifications]
message_telegram_bot=false
message_telegram_user=false
call_telegram_user=false
call_ios=true
''')
    return load_config(tmp_path / "config.toml")


class Writer:
    def __init__(self):
        self.commands = []

    def is_closing(self):
        return False

    def write(self, value):
        self.commands.append(json.loads(value))

    async def drain(self):
        pass


def device():
    return {"accounts": [ACCOUNT], "environment": "sandbox", "apns_token": "ab" * 32, "voip_token": "cd" * 32}


def ringing(call_id="call-1"):
    return {"type": "call", "account": ACCOUNT, "account_index": 0, "call_id": call_id, "state": "ringing", "direction": "incoming", "peer": "+123456789"}


def test_mobile_only_runtime_and_mutual_call_destinations(tmp_path):
    config = configuration(tmp_path)
    validate_runtime(config)
    for destination in ("call_telegram_user", "message_telegram_bot", "message_telegram_user"):
        rules = dataclasses.replace(config.notifications, call_ios=False, **{destination: True})
        with pytest.raises(ValueError, match="telegram api_key"):
            validate_runtime(dataclasses.replace(config, notifications=rules))
    with pytest.raises(ValueError, match="mutually exclusive"):
        validate_runtime(dataclasses.replace(config, notifications=dataclasses.replace(config.notifications, call_telegram_user=True)))
    with pytest.raises(ValueError, match="mobile backend"):
        validate_mobile(dataclasses.replace(config, mobile=dataclasses.replace(config.mobile, enabled=False)))


def test_mobile_registration_auth_empty_accounts_and_token_removal(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        headers = {"Authorization": "Bearer " + TOKEN}
        try:
            assert (await client.post("/api/mobile/register", json={})).status == 401
            response = await client.post("/api/mobile/register", headers=headers, json={"device_id": "phone-1", **device()})
            assert response.status == 200
            assert (await response.json())["accounts"][0]["account"] == ACCOUNT
            response = await client.post("/api/mobile/register", headers=headers, json={"device_id": "phone-1", "environment": "production", "accounts": []})
            assert response.status == 200
            assert (await response.json())["accounts"] == []
            assert backend.devices["phone-1"]["voip_token"] == ""
            assert backend.devices["phone-1"]["apns_token"] == ""
            forbidden = await client.get("/api/mobile/messages?device_id=phone-1&account=" + ACCOUNT.replace("+", "%2B"), headers=headers)
            assert forbidden.status == 403
            recovered = MobileBackend(backend.config)
            assert recovered.devices["phone-1"]["accounts"] == []
            await recovered.close()
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_call_arbitration_audio_and_dtmf(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        backend.devices = {"one": device(), "two": device()}
        writer = Writer()
        backend.attach_monitor(writer)
        event = ringing()
        assert await backend.handle_event(event)
        command = {"type": "answer_call", "account": ACCOUNT, "call_id": "call-1"}
        await backend.command("one", command)
        with pytest.raises(ValueError, match="another device"):
            await backend.command("two", command)
        await backend.command("one", {**command, "type": "call_audio", "audio": base64.b64encode(bytes(320)).decode()})
        await backend.command("one", {**command, "type": "call_dtmf", "digit": "#"})
        assert [item["type"] for item in writer.commands] == ["answer_call", "call_audio", "call_dtmf"]
        assert writer.commands[0]["mode"] == "bridge"
        connected = {**backend.calls[(0, "call-1")], "state": "connected"}
        assert backend._for_device(connected, "two")["reason"] == "answered_elsewhere"
        assert backend._for_device(connected, "one")["state"] == "connected"
        await backend.handle_event({**event, "state": "ended"})
        with pytest.raises(ValueError, match="no longer available"):
            await backend.command("one", command)
        await backend.close()
    asyncio.run(exercise())


def test_outgoing_call_tracks_request_and_releases_account(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        backend.devices = {"one": device()}
        writer = Writer()
        backend.attach_monitor(writer)
        command = {"type": "dial_call", "account": ACCOUNT, "number": "+123456789", "request_id": "out-1"}
        await backend.command("one", command)
        with pytest.raises(ValueError, match="already has a call"):
            await backend.command("one", {**command, "request_id": "out-2"})
        event = {**ringing("out-call"), "state": "dialing", "direction": "outgoing", "request_id": "out-1"}
        assert await backend.handle_event(event)
        assert backend.owners[(0, "out-call")] == "one"
        await backend.handle_event({**event, "state": "ended"})
        await backend.command("one", {**command, "request_id": "out-2"})
        assert writer.commands[-1]["request_id"] == "out-2"
        await backend.close()
    asyncio.run(exercise())


def test_ios_route_never_starts_telegram_and_bark_keeps_call(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        backend = MobileBackend(config)
        class Sink:
            async def incoming_call(self, event):
                raise AssertionError("iOS calls must not start Telegram")
        class Notifications:
            def __init__(self):
                self.events = []
            def enqueue(self, event):
                self.events.append(event)
        notifications = Notifications()
        store = DeliveryStore(tmp_path / "events.sqlite3")
        try:
            await _dispatch(ringing(), Sink(), store, notifications, backend)
            assert len(notifications.events) == 1
        finally:
            store.close()
            await backend.close()
    asyncio.run(exercise())


def test_foreground_push_is_kept_and_voip_is_ringing_only(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        config = dataclasses.replace(config, apns=dataclasses.replace(config.apns, enabled=True))
        backend = MobileBackend(config)
        backend.devices = {"one": device()}
        backend.connections["one"] = (None, asyncio.Queue(maxsize=128))
        sent = []
        async def send(token, env, payload, *, voip):
            sent.append((payload, voip))
        backend.provider.send = send
        await backend.handle_event(ringing())
        await backend.handle_event(ringing())
        await asyncio.gather(*backend.push_tasks)
        await backend.handle_event({**ringing(), "state": "ended"})
        await backend.handle_event({"type": "sms", "account": ACCOUNT, "account_index": 0, "event_id": "sms-1", "sender": "10086", "text": "test"})
        await asyncio.gather(*backend.push_tasks)
        assert len(sent) == 2
        assert sent[0][0]["state"] == "ringing" and sent[0][1]
        assert sent[1][0]["event_id"] == "sms-1" and not sent[1][1]
        backend.connections.clear()
        await backend.close()
    asyncio.run(exercise())


def test_websocket_snapshot_history_and_command_roundtrip(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        backend = MobileBackend(config)
        backend.devices = {"one": device()}
        writer = Writer()
        backend.attach_monitor(writer)
        store = DeliveryStore(config.session.parent / "events.sqlite3")
        store.add_message({"event_id": "long-sms", "account_index": 0, "account": ACCOUNT, "sender": "10086", "text": "x" * 1000})
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        headers = {"Authorization": "Bearer " + TOKEN}
        try:
            await backend.handle_event(ringing())
            ws = await client.ws_connect("/api/mobile/ws?device_id=one", headers=headers, compress=15)
            assert ws.compress == 0  # Match the uncompressed URLSession transport.
            snapshot = await ws.receive_json()
            assert len(snapshot["calls"]) == 1
            assert snapshot["calls"][0]["call_uuid"]
            await ws.send_json({"type": "answer_call", "account": ACCOUNT, "call_id": "call-1", "request_id": "answer-1"})
            assert (await ws.receive_json())["type"] == "command_result"
            assert writer.commands[-1]["type"] == "answer_call"
            await backend.handle_event({**ringing(), "state": "connected"})
            assert (await ws.receive_json())["state"] == "connected"
            response = await client.get("/api/mobile/messages?device_id=one&account=%2B8613800000001", headers=headers)
            messages = (await response.json())["messages"]
            assert messages[0]["event_id"] == "long-sms"
            assert len(messages[0]["text"]) == 1000
            await ws.close()
        finally:
            await client.close()
            await backend.close()
            store.close()
    asyncio.run(exercise())


def test_telegram_calls_are_absent_from_mobile_snapshot(tmp_path):
    async def exercise():
        config = configuration(tmp_path)
        config = dataclasses.replace(config, notifications=dataclasses.replace(config.notifications, call_ios=False, call_telegram_user=True))
        backend = MobileBackend(config)
        backend.devices = {"one": device()}
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            assert not await backend.handle_event(ringing())
            ws = await client.ws_connect("/api/mobile/ws?device_id=one", headers={"Authorization": "Bearer " + TOKEN})
            assert (await ws.receive_json())["calls"] == []
            await ws.close()
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_failed_dial_and_disconnection_release_only_owned_calls(tmp_path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        backend.devices = {"one": device(), "two": device()}
        writer = Writer()
        backend.attach_monitor(writer)
        command = {"type": "dial_call", "account": ACCOUNT, "number": "+123456789", "request_id": "failed"}
        await backend.command("one", command)
        await backend.handle_event({"type": "call", "account_index": 0, "account": ACCOUNT, "direction": "outgoing", "state": "dial_rejected", "request_id": "failed"})
        assert not backend.outgoing and not backend.calls
        await backend.handle_event(ringing())
        await backend.command("one", {"type": "answer_call", "account": ACCOUNT, "call_id": "call-1"})
        before = len(writer.commands)
        await backend._release_device_calls("two")
        assert len(writer.commands) == before
        await backend._release_device_calls("one")
        assert writer.commands[-1]["type"] == "hangup_call"
        assert writer.commands[-1]["call_id"] == "call-1"
        await backend.close()
    asyncio.run(exercise())

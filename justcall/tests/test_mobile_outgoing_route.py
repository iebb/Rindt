import asyncio
import base64
import dataclasses

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.daemon import DeliveryStore, _dispatch
from justcall.mobile import MobileBackend
from test_mobile import ACCOUNT, TOKEN, Writer, configuration, device, ringing


class Sink:
    def __init__(self):
        self.calls = []
        self.audio = []

    async def incoming_call(self, event):
        self.calls.append(event)

    async def call_audio(self, event):
        self.audio.append(event)


class Notifications:
    def __init__(self):
        self.events = []

    def enqueue(self, event):
        self.events.append(event)


def backend_for_route(tmp_path, route):
    config = configuration(tmp_path)
    config = dataclasses.replace(config, notifications=dataclasses.replace(
        config.notifications, call_ios=route == "ios", call_telegram_user=route == "telegram",
    ))
    backend = MobileBackend(config)
    backend.devices = {"one": device(), "two": device()}
    writer = Writer()
    backend.attach_monitor(writer)
    return backend, writer


@pytest.mark.parametrize("incoming_route", ["ios", "telegram", "none"])
def test_mobile_outgoing_reconnect_audio_and_controls_ignore_incoming_destination(tmp_path, incoming_route):
    async def exercise():
        backend, writer = backend_for_route(tmp_path, incoming_route)
        sink = Sink()
        store = DeliveryStore(tmp_path / "events.sqlite3")
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            await backend.command("one", {
                "type": "dial_call", "account": ACCOUNT, "number": "+123456789", "request_id": "out-1",
            })
            assert writer.commands[-1]["type"] == "dial_call"
            event = {**ringing("out-call"), "state": "dialing", "direction": "outgoing", "request_id": "out-1"}
            await _dispatch(event, sink, store, mobile=backend)
            assert backend.owners[(0, "out-call")] == "one"
            # Reconnecting the initiating phone must restore its outgoing call
            # even when incoming calls are routed to Telegram or not forwarded.
            ws = await client.ws_connect("/api/mobile/ws?device_id=one", headers={"Authorization": "Bearer " + TOKEN})
            snapshot = await ws.receive_json()
            assert [(call["call_id"], call["direction"]) for call in snapshot["calls"]] == [("out-call", "outgoing")]
            await _dispatch({**event, "state": "connected"}, sink, store, mobile=backend)
            assert (await ws.receive_json())["state"] == "connected"

            pcm = base64.b64encode(bytes(320)).decode()
            audio = {"type": "call_audio", "account": ACCOUNT, "account_index": 0, "call_id": "out-call", "audio": pcm, "sample_rate": 8000}
            await _dispatch(audio, sink, store, mobile=backend)
            assert (await ws.receive_json())["audio"] == pcm
            for value in (
                {"type": "call_audio", "audio": pcm},
                {"type": "call_dtmf", "digit": "#"},
                {"type": "hangup_call"},
            ):
                command = {"account": ACCOUNT, "call_id": "out-call", **value}
                with pytest.raises(ValueError, match="another device"):
                    await backend.command("two", command)
                await backend.command("one", command)
            assert [command["type"] for command in writer.commands] == ["dial_call", "call_audio", "call_dtmf", "hangup_call"]
            assert sink.calls == [] and sink.audio == []
            await _dispatch({**event, "state": "ended"}, sink, store, mobile=backend)
            assert (await ws.receive_json())["state"] == "ended"
            assert not backend.calls and not backend.owners and not backend.outgoing
            await ws.close()
        finally:
            await client.close()
            await backend.close()
            store.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("incoming_route", ["telegram", "none"])
def test_mobile_cannot_take_over_non_ios_incoming_call_and_bark_still_receives_event(tmp_path, incoming_route):
    async def exercise():
        backend, writer = backend_for_route(tmp_path, incoming_route)
        sink, notifications = Sink(), Notifications()
        store = DeliveryStore(tmp_path / "events.sqlite3")
        try:
            event = ringing()
            await _dispatch(event, sink, store, notifications, backend)
            assert sink.calls == [event]
            assert notifications.events == [event]
            assert not backend.mobile_calls
            for kind, message in (("answer_call", "incoming call destination"), ("hangup_call", "another service"), ("call_audio", "before sending audio"), ("call_dtmf", "before sending audio")):
                with pytest.raises(ValueError, match=message):
                    await backend.command("one", {"type": kind, "account": ACCOUNT, "call_id": "call-1"})
            with pytest.raises(ValueError, match="already has a call"):
                await backend.command("one", {"type": "dial_call", "account": ACCOUNT, "number": "+123456789", "request_id": "overlap"})
            assert writer.commands == [] and not backend.owners
        finally:
            await backend.close()
            store.close()
    asyncio.run(exercise())


def test_mobile_pending_dial_cancellation_and_authorization_do_not_depend_on_incoming_route(tmp_path):
    async def exercise():
        backend, writer = backend_for_route(tmp_path, "telegram")
        try:
            dial = {"type": "dial_call", "account": ACCOUNT, "number": "+123456789", "request_id": "pending"}
            with pytest.raises(ValueError, match="no longer registered"):
                await backend.command("unknown", dial)
            with pytest.raises(ValueError, match="Account is not registered"):
                await backend.command("one", {**dial, "account": "+199999999"})
            await backend.command("one", dial)
            cancel = {"type": "hangup_call", "account": ACCOUNT, "request_id": "pending"}
            with pytest.raises(ValueError, match="no longer available"):
                await backend.command("two", cancel)
            await backend.command("one", cancel)
            assert [command["type"] for command in writer.commands] == ["dial_call", "hangup_call"]
            assert writer.commands[-1]["request_id"] == "pending"
        finally:
            await backend.close()
    asyncio.run(exercise())


def test_ios_incoming_destination_does_not_capture_telegram_outgoing_events(tmp_path):
    async def exercise():
        backend, _ = backend_for_route(tmp_path, "ios")
        sink = Sink()
        store = DeliveryStore(tmp_path / "events.sqlite3")
        try:
            event = {**ringing("telegram-out"), "state": "dialing", "direction": "outgoing", "request_id": "telegram-request"}
            audio = {"type": "call_audio", "account_index": 0, "account": ACCOUNT, "call_id": "telegram-out", "audio": base64.b64encode(bytes(320)).decode()}
            await _dispatch(event, sink, store, mobile=backend)
            await _dispatch(audio, sink, store, mobile=backend)
            assert sink.calls == [event]
            assert sink.audio == [audio]
            assert not backend.mobile_calls and not backend.owners
        finally:
            await backend.close()
            store.close()
    asyncio.run(exercise())

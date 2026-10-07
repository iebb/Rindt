import asyncio
import base64

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.daemon import DeliveryStore, _dispatch, _reset_mobile_bridge
from test_mobile import ACCOUNT, TOKEN, ringing
from test_mobile_outgoing_route import Sink, backend_for_route


def media_offer(call_id="direct-call", revision=1):
    return {
        "type": "call_media", "state": "offer", "account": ACCOUNT,
        "account_index": 0, "call_id": call_id, "media_mode": "direct_mobile",
        "media_revision": revision, "codec_payload_type": 8,
        "media_fields": {"endpoint": "#synthetic:sarc -h 3110 -p 19058;", "content": "#synthetic-content"},
    }


@pytest.mark.parametrize("direction", ["incoming", "outgoing"])
def test_direct_media_is_owned_and_relay_requires_matching_closed_attempt(tmp_path, direction):
    async def exercise():
        backend, writer = backend_for_route(tmp_path, "ios" if direction == "incoming" else "telegram")
        sink = Sink()
        store = DeliveryStore(tmp_path / "events.sqlite3")
        queues = {name: asyncio.Queue() for name in ("one", "two")}
        backend.connections = {name: (None, queue) for name, queue in queues.items()}
        event = {**ringing("direct-call"), "direction": direction}
        try:
            if direction == "incoming":
                await _dispatch(event, sink, store, mobile=backend)
                await backend.command("one", {
                    "type": "answer_call", "account": ACCOUNT, "call_id": "direct-call", "media_mode": "direct_mobile",
                })
            else:
                await backend.command("one", {
                    "type": "dial_call", "account": ACCOUNT, "number": "+123456789",
                    "request_id": "direct-dial", "media_mode": "direct_mobile",
                })
                event.update(state="dialing", request_id="direct-dial")
            assert writer.commands[-1]["media_mode"] == "direct_mobile"
            event.update(state="connected", media_mode="direct_mobile")
            await _dispatch(event, sink, store, mobile=backend)
            for queue in queues.values():
                while not queue.empty():
                    queue.get_nowait()

            offer = media_offer()
            await _dispatch(offer, sink, store, mobile=backend)
            assert queues["one"].get_nowait() == offer
            assert queues["two"].empty()
            assert sink.calls == [] and sink.audio == []

            control = {"account": ACCOUNT, "call_id": "direct-call", "media_revision": 1}
            for kind in ("call_media_ready", "call_media_fallback"):
                with pytest.raises(ValueError, match="another device"):
                    await backend.command("two", {**control, "type": kind})
                for revision in (0, 2, True):
                    with pytest.raises(ValueError, match="no longer current"):
                        await backend.command("one", {**control, "type": kind, "media_revision": revision})
            await backend.command("one", {**control, "type": "call_media_ready"})
            assert writer.commands[-1]["media_revision"] == 1

            pcm = base64.b64encode(bytes(320)).decode()
            before = len(writer.commands)
            await backend.command("one", {**control, "type": "call_audio", "audio": pcm})
            await backend.command("one", {**control, "type": "call_dtmf", "digit": "#"})
            await _dispatch({**event, "type": "call_audio", "audio": pcm}, sink, store, mobile=backend)
            assert len(writer.commands) == before
            assert queues["one"].empty() and queues["two"].empty()

            await backend.command("one", {**control, "type": "call_media_fallback"})
            assert writer.commands[-1]["type"] == "call_media_fallback"
            relay = {**offer, "state": "relay", "media_mode": "relay", "media_fields": {}}
            await _dispatch(relay, sink, store, mobile=backend)
            assert queues["one"].get_nowait() == relay
            assert backend.calls[(0, "direct-call")]["media_mode"] == "relay"
            # A late duplicate offer cannot reopen the failed direct transport.
            await _dispatch(offer, sink, store, mobile=backend)
            assert backend.media_routes[(0, "direct-call")] == relay
            assert queues["one"].empty()
            await backend.command("one", {**control, "type": "call_audio", "audio": pcm})
            assert writer.commands[-1]["type"] == "call_audio"

            newer = media_offer(revision=2)
            await _dispatch(newer, sink, store, mobile=backend)
            assert queues["one"].get_nowait() == newer
            before = len(writer.commands)
            for kind in ("call_media_ready", "call_media_fallback"):
                await backend.command("one", {**control, "type": kind})
                assert queues["one"].get_nowait() == newer
            assert len(writer.commands) == before
            assert backend.calls[(0, "direct-call")]["state"] == "connected"
            await _reset_mobile_bridge(backend)
            assert not backend.media_routes and not backend.calls
        finally:
            backend.connections.clear()
            await backend.close()
            store.close()
    asyncio.run(exercise())


def test_reconnect_replays_media_only_to_owner_and_keeps_relay_decision(tmp_path):
    async def exercise():
        backend, _ = backend_for_route(tmp_path, "ios")
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        headers = {"Authorization": "Bearer " + TOKEN}
        try:
            await backend.handle_event(ringing("direct-call"))
            await backend.command("one", {
                "type": "answer_call", "account": ACCOUNT, "call_id": "direct-call", "media_mode": "direct_mobile",
            })
            await backend.handle_event({**ringing("direct-call"), "state": "connected", "media_mode": "direct_mobile"})
            offer = media_offer()
            await backend.handle_event(offer)
            for state in ("offer", "relay"):
                decision = offer if state == "offer" else {**offer, "state": "relay", "media_mode": "relay", "media_fields": {}}
                await backend.handle_event(decision)
                ws = await client.ws_connect("/api/mobile/ws?device_id=one", headers=headers)
                assert (await ws.receive_json())["type"] == "snapshot"
                assert await asyncio.wait_for(ws.receive_json(), 1) == decision
                other = await client.ws_connect("/api/mobile/ws?device_id=two", headers=headers)
                snapshot = await other.receive_json()
                assert snapshot["calls"][0]["reason"] == "answered_elsewhere"
                # A following account event is next: no route was queued for it.
                await backend.handle_event({"type": "ready", "account": ACCOUNT, "account_index": 0})
                assert (await asyncio.wait_for(other.receive_json(), 1))["type"] == "ready"
                await ws.close()
                await other.close()
            await backend.handle_event({**ringing("direct-call"), "state": "ended"})
            assert not backend.media_routes
            await backend.handle_event(offer)
            assert not backend.media_routes
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())

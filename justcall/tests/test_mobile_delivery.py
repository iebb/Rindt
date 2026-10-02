import asyncio
import dataclasses

import pytest

import justcall.mobile as mobile_module
from justcall.mobile import MobileBackend
from test_mobile import ACCOUNT, configuration, device, ringing


SMS = {"type": "sms", "account": ACCOUNT, "account_index": 0, "event_id": "sms-ack", "sender": "10086", "text": "test"}


def backend_with_push(tmp_path, monkeypatch, *, ios_calls=True):
    monkeypatch.setattr(mobile_module, "PUSH_ACK_TIMEOUT", 0.01)
    config = configuration(tmp_path)
    config = dataclasses.replace(
        config,
        apns=dataclasses.replace(config.apns, enabled=True),
        notifications=dataclasses.replace(config.notifications, call_ios=ios_calls),
    )
    backend = MobileBackend(config)
    backend.devices = {"one": device(), "two": device()}
    backend.devices["two"]["apns_token"] = "ef" * 32
    backend.devices["two"]["voip_token"] = "12" * 32
    backend.connections = {key: (None, asyncio.Queue(maxsize=128)) for key in backend.devices}
    sent = []

    async def send(token, environment, payload, *, voip):
        sent.append((token, payload, voip))

    backend.provider.send = send
    return backend, sent


@pytest.mark.parametrize("event,ios_calls", [(SMS, False), (ringing(), True)])
def test_confirmed_foreground_delivery_cancels_only_own_push(tmp_path, monkeypatch, event, ios_calls):
    async def exercise():
        backend, sent = backend_with_push(tmp_path, monkeypatch, ios_calls=ios_calls)
        try:
            await backend.handle_event(event)
            shown = backend.connections["one"][1].get_nowait()
            other = backend.connections["two"][1].get_nowait()
            assert shown["delivery_id"] != other["delivery_id"]
            await backend.command("one", {"type": "event_ack", "delivery_id": shown["delivery_id"]})
            await asyncio.gather(*backend.push_tasks, return_exceptions=True)
            assert len(sent) == 1
            assert sent[0][0] == backend.devices["two"]["voip_token" if event["type"] == "call" else "apns_token"]
            assert not backend.pending_pushes
        finally:
            backend.connections.clear()
            await backend.close()
    asyncio.run(exercise())


def test_socket_without_display_ack_still_receives_push_and_ack_cannot_cross_devices(tmp_path, monkeypatch):
    async def exercise():
        backend, sent = backend_with_push(tmp_path, monkeypatch)
        try:
            await backend.handle_event(SMS)
            shown = backend.connections["one"][1].get_nowait()
            await backend.command("two", {"type": "event_ack", "delivery_id": shown["delivery_id"]})
            with pytest.raises(ValueError, match="no longer registered"):
                await backend.command("unknown", {"type": "event_ack", "delivery_id": shown["delivery_id"]})
            await asyncio.gather(*backend.push_tasks)
            assert len(sent) == 2
            assert not backend.pending_pushes
            # A delayed acknowledgement cannot affect a future notification.
            await backend.command("one", {"type": "event_ack", "delivery_id": shown["delivery_id"]})
            await backend.handle_event({**SMS, "event_id": "next"})
            await asyncio.gather(*backend.push_tasks)
            assert len(sent) == 4
        finally:
            backend.connections.clear()
            await backend.close()
    asyncio.run(exercise())


def test_ringing_snapshot_can_ack_and_ended_call_never_pushes_late(tmp_path, monkeypatch):
    async def exercise():
        backend, sent = backend_with_push(tmp_path, monkeypatch)
        try:
            await backend.handle_event(ringing())
            first = backend.connections["one"][1].get_nowait()
            await backend.handle_event(ringing())
            snapshot = backend._for_device(backend.calls[(0, "call-1")], "one")
            assert snapshot["delivery_id"] == first["delivery_id"]
            await backend.command("one", {"type": "event_ack", "delivery_id": snapshot["delivery_id"]})
            await backend.handle_event({**ringing(), "state": "ended"})
            await asyncio.gather(*backend.push_tasks, return_exceptions=True)
            assert sent == []
        finally:
            backend.connections.clear()
            await backend.close()
    asyncio.run(exercise())


def test_close_cancels_pending_notification_fallbacks(tmp_path, monkeypatch):
    async def exercise():
        backend, sent = backend_with_push(tmp_path, monkeypatch)
        await backend.handle_event(SMS)
        backend.connections.clear()
        await backend.close()
        assert not backend.pending_pushes
        assert not backend.push_tasks
        assert sent == []
    asyncio.run(exercise())

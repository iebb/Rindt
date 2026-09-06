import asyncio

from aiohttp import web
from aiohttp.test_utils import TestServer

from justcall.config import BarkConfig, NotificationRules
from justcall.notifications import NotificationManager, _supports_event, send_bark


def _rules(**overrides) -> NotificationRules:
    values = {
        "message_telegram_bot": True,
        "message_telegram_user": False,
        "message_bark": True,
        "call_telegram_user": True,
        "call_bark": True,
        "record_unanswered": True,
        "record_after_seconds": 20,
    }
    values.update(overrides)
    return NotificationRules(**values)


def test_bark_delivery_uses_v2_push_without_blocking_dispatch() -> None:
    asyncio.run(_exercise_bark_delivery())


async def _exercise_bark_delivery() -> None:
    received = []

    async def push(request):
        received.append(await request.json())
        return web.json_response({"code": 200, "message": "success"})

    app = web.Application()
    app.router.add_post("/push", push)
    server = TestServer(app)
    await server.start_server()
    config = BarkConfig(
        server_url=str(server.make_url("")).rstrip("/"),
        device_key="synthetic-device-key",
        group="JustCall",
        sound="minuet",
        level="timeSensitive",
        continuous_call=True,
    )
    manager = NotificationManager(config, _rules())
    try:
        await manager.start()
        manager.enqueue(
            {
                "type": "sms",
                "account": "138 0000 0001",
                "sender": "10086",
                "text": "测试短信",
            }
        )
        manager.enqueue(
            {"type": "call", "account": "138 0000 0001", "peer": "10010"}
        )
        await asyncio.wait_for(manager.queue.join(), timeout=1)
    finally:
        await manager.close()
        await server.close()

    assert len(received) == 2
    assert received[0] == {
        "device_key": "synthetic-device-key",
        "title": "短信 · 138 0000 0001",
        "body": "10086\n测试短信",
        "level": "timeSensitive",
        "group": "JustCall",
        "sound": "minuet",
    }
    assert received[1]["title"] == "来电 · 138 0000 0001"
    assert received[1]["call"] == "1"


def test_bark_http_error_does_not_expose_device_key() -> None:
    asyncio.run(_exercise_bark_error())


async def _exercise_bark_error() -> None:
    async def reject(_request):
        return web.Response(status=503)

    app = web.Application()
    app.router.add_post("/push", reject)
    server = TestServer(app)
    await server.start_server()
    config = BarkConfig(
        server_url=str(server.make_url("")).rstrip("/"),
        device_key="must-not-appear",
        group="",
        sound="",
        level="active",
        continuous_call=False,
    )
    try:
        try:
            await send_bark(config, "test", "body")
        except RuntimeError as error:
            assert "503" in str(error)
            assert config.device_key not in str(error)
        else:
            raise AssertionError("Bark failure was not reported")
    finally:
        await server.close()


def test_bark_only_accepts_incoming_ringing_call_events() -> None:
    rules = _rules()
    assert _supports_event(rules, {"type": "call", "state": "ringing"})
    assert not _supports_event(rules, {"type": "call", "state": "connected"})
    assert not _supports_event(
        rules, {"type": "call", "state": "ringing", "direction": "outgoing"}
    )

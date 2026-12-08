import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

from justcall.daemon import DeliveryStore, _dispatch, _replay_pending, _sms_delivery_loop, _start_telegram, _deliver_pending_sms
from justcall.telegram import TelegramSink


def test_delivery_store(tmp_path) -> None:
    store = DeliveryStore(tmp_path / "events.sqlite3")
    try:
        assert not store.contains("event")
        store.add("event")
        assert store.contains("event")
        store.add_message(
            {
                "event_id": "message",
                "account_index": 2,
                "account": "+10000000000",
                "sender": "+12223334444",
                "text": "synthetic",
            }
        )
        assert store.recent_messages("2", 10)[0]["text"] == "synthetic"
        assert store.recent_messages("+10000000000", 10)[0]["account_index"] == 2
    finally:
        store.close()


def test_replay_pending_events(tmp_path) -> None:
    class Sink:
        def __init__(self) -> None:
            self.messages = []

        async def sms(self, event) -> bool:
            self.messages.append(event)
            return True

    pending = tmp_path / "monitor-events.jsonl"
    pending.write_text(
        json.dumps({"type": "sms", "event_id": "one", "text": "synthetic"}) + "\n"
        + json.dumps({"type": "status", "error": "old"}) + "\n",
        encoding="utf-8",
    )
    store = DeliveryStore(tmp_path / "events.sqlite3")
    sink = Sink()
    try:
        asyncio.run(_replay_pending(pending, sink, store))
        assert [event["event_id"] for event in sink.messages] == ["one"]
        assert store.contains("one")
        assert not pending.exists()
    finally:
        store.close()


def test_telegram_startup_replays_stored_sms_once_after_restart(tmp_path):
    async def exercise():
        sink = TelegramSink.__new__(TelegramSink)
        sink.ready = False
        sink.config = SimpleNamespace(notifications=SimpleNamespace(
            message_telegram_bot=True, message_telegram_user=False), allowed_user_ids=(123,), target_user_id=123)
        sink.bot = SimpleNamespace(send_message=AsyncMock())
        async def start():
            sink.ready = True

        sink.start = start
        event = {"type": "sms", "event_id": "startup", "account": "+10000000000", "text": "hello"}
        path = tmp_path / "events.sqlite3"
        store = DeliveryStore(path)
        sink.deliveries = store
        notifications = SimpleNamespace(enqueue=Mock())
        await _dispatch(event, sink, store, notifications)
        await _dispatch(event, sink, store, notifications)
        assert notifications.enqueue.call_count == 1
        assert not store.contains("startup")
        assert not sink.bot.send_message.called
        store.close()
        store = DeliveryStore(path)
        sink.deliveries = store
        delivered = asyncio.Event()
        sink.bot.send_message.side_effect = lambda *_args, **_kwargs: delivered.set()
        worker = asyncio.create_task(_sms_delivery_loop(sink, store))
        try:
            await asyncio.gather(
                _start_telegram(sink, store, None),
                _dispatch(event, sink, store, notifications, defer_sms=True),
            )
            await asyncio.wait_for(delivered.wait(), 1)
            assert store.contains("startup")
            assert not store.pending_messages()
            assert sink.bot.send_message.await_count == 1
            assert notifications.enqueue.call_count == 1
        finally:
            worker.cancel()
            await asyncio.gather(worker, return_exceptions=True)
            store.close()
    asyncio.run(exercise())


def test_buffered_sms_are_available_without_telegram_and_survive_a_partial_line(tmp_path):
    async def exercise():
        account = "+10000000000"
        pending = tmp_path / "monitor-events.jsonl"
        pending.write_text(
            '{"type":"sms","event_id":"first","account":"+10000000000"}\n'
            '{"type":"sms"\n'
            '{"type":"sms","event_id":"last","account":"+10000000000"}\n',
            encoding="utf-8",
        )
        store = DeliveryStore(tmp_path / "events.sqlite3")
        sink = SimpleNamespace(ready=False, sms=AsyncMock())
        mobile = SimpleNamespace(reloading=False, handle_event=AsyncMock())
        try:
            await _replay_pending(pending, sink, store, mobile=mobile, defer_sms=True)
            assert [event["event_id"] for event in store.pending_messages()] == ["first", "last"]
            assert len(store.recent_messages(account, 10)) == 2
            assert mobile.handle_event.await_count == 2
            sink.sms.assert_not_awaited()
            assert not pending.exists()
        finally:
            store.close()
    asyncio.run(exercise())


def test_failed_telegram_sms_remains_pending(tmp_path):
    async def exercise():
        sink = TelegramSink.__new__(TelegramSink)
        sink.ready = True
        sink.config = SimpleNamespace(notifications=SimpleNamespace(
            message_telegram_bot=True, message_telegram_user=False), allowed_user_ids=(123,), target_user_id=123)
        sink.bot = SimpleNamespace(send_message=AsyncMock(side_effect=RuntimeError("offline")))
        store = DeliveryStore(tmp_path / "events.sqlite3")
        sink.deliveries = store
        try:
            await _dispatch({"type": "sms", "event_id": "retry"}, sink, store)
            assert not store.contains("retry")
            sink.bot.send_message.side_effect = None
            await _deliver_pending_sms(sink, store)
            assert store.contains("retry")
        finally:
            store.close()
    asyncio.run(exercise())

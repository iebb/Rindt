import asyncio
import json

from justcall.daemon import DeliveryStore, _replay_pending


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

        async def sms(self, event) -> None:
            self.messages.append(event)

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

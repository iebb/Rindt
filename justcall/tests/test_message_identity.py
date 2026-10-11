import asyncio
import sqlite3

from justcall.daemon import DeliveryStore, _dispatch


ACCOUNT = "+85261234567"
SMS = {"type": "sms", "account": ACCOUNT, "account_index": 0,
       "event_id": "original-id", "sender": "10086", "text": "same text", "message_key": "v1:stable-fixture"}


class Sink:
    def __init__(self):
        self.messages = []

    async def sms(self, event):
        self.messages.append(dict(event))
        return True


def test_additive_migration_and_natural_replay_enrich_old_row_without_delivery(tmp_path):
    path = tmp_path / "events.sqlite3"
    with sqlite3.connect(path) as connection:
        connection.execute("CREATE TABLE delivered (event_id TEXT PRIMARY KEY, delivered_at TEXT DEFAULT CURRENT_TIMESTAMP)")
        connection.execute("CREATE TABLE messages (event_id TEXT PRIMARY KEY, account_index INTEGER NOT NULL, account TEXT NOT NULL, sender TEXT NOT NULL, text TEXT NOT NULL, received_at TEXT DEFAULT CURRENT_TIMESTAMP)")
        connection.execute("INSERT INTO delivered VALUES (?, ?)", (SMS["event_id"], "2020-01-01 00:00:00"))
        connection.execute("INSERT INTO messages VALUES (?, ?, ?, ?, ?, ?)", (SMS["event_id"], 0, ACCOUNT, "10086", "same text", "2020-01-01 00:00:00"))
    store = DeliveryStore(path)
    sink = Sink()
    try:
        assert store.connection.execute("SELECT message_key FROM messages").fetchone() == (None,)
        asyncio.run(_dispatch(SMS, sink, store))
        assert not sink.messages
        assert store.connection.execute("SELECT event_id, account_index, received_at, message_key FROM messages").fetchone() == (SMS["event_id"], 0, "2020-01-01 00:00:00", SMS["message_key"])
        assert store.connection.execute("SELECT * FROM delivered").fetchall() == [(SMS["event_id"], "2020-01-01 00:00:00")]
    finally:
        store.close()
    reopened = DeliveryStore(path)
    try:
        assert reopened.contains_message({**SMS, "event_id": "index-changed-after-upgrade", "account_index": 3})
        assert reopened.connection.execute("SELECT count(*) FROM messages").fetchone() == (1,)
    finally:
        reopened.close()


def test_new_messages_deduplicate_across_account_index_without_changing_original_id(tmp_path):
    store = DeliveryStore(tmp_path / "events.sqlite3")
    sink = Sink()
    async def exercise():
        await _dispatch(SMS, sink, store)
        await _dispatch({**SMS, "event_id": "reordered-id", "account_index": 4}, sink, store)
    try:
        asyncio.run(exercise())
        assert [event["event_id"] for event in sink.messages] == [SMS["event_id"]]
        assert store.contains(SMS["event_id"])
        assert not store.contains("reordered-id")
        assert store.contains_message({**SMS, "event_id": "reordered-id", "account_index": 4})
        assert store.connection.execute("SELECT event_id, account_index, message_key FROM messages").fetchall() == [(SMS["event_id"], 0, SMS["message_key"])]
    finally:
        store.close()


def test_message_key_is_account_scoped_and_equal_text_does_not_imply_duplicates(tmp_path):
    store = DeliveryStore(tmp_path / "events.sqlite3")
    sink = Sink()
    async def exercise():
        await _dispatch(SMS, sink, store)
        await _dispatch({**SMS, "event_id": "other-account", "account": "+85361234567", "account_index": 1}, sink, store)
        await _dispatch({**SMS, "event_id": "new-provider-id", "message_key": "v1:different-provider-message"}, sink, store)
    try:
        asyncio.run(exercise())
        assert len(sink.messages) == 3
        assert store.connection.execute("SELECT count(*) FROM messages").fetchone() == (3,)
    finally:
        store.close()


def test_unkeyed_old_history_is_not_guessed_from_sender_and_text(tmp_path):
    store = DeliveryStore(tmp_path / "events.sqlite3")
    sink = Sink()
    try:
        legacy = {key: value for key, value in SMS.items() if key != "message_key"}
        store.add_message(legacy)
        store.add(legacy["event_id"])
        asyncio.run(_dispatch({**SMS, "event_id": "different-legacy-id", "account_index": 5}, sink, store))
        assert len(sink.messages) == 1
        assert store.connection.execute("SELECT count(*) FROM messages").fetchone() == (2,)
        assert store.connection.execute("SELECT message_key FROM messages WHERE event_id = ?", (SMS["event_id"],)).fetchone() == (None,)
    finally:
        store.close()


def test_stored_but_undelivered_message_remains_retryable_without_duplicate_history(tmp_path):
    store = DeliveryStore(tmp_path / "events.sqlite3")
    sink = Sink()
    try:
        store.add_message(SMS)
        retry = {**SMS, "event_id": "retry-at-new-index", "account_index": 6}
        assert not store.contains_message(retry)
        asyncio.run(_dispatch(retry, sink, store))
        assert [event["event_id"] for event in sink.messages] == [retry["event_id"]]
        assert store.contains(SMS["event_id"])
        assert store.contains_message(retry)
        assert not store.contains(retry["event_id"])
        assert store.connection.execute("SELECT event_id FROM messages").fetchall() == [(SMS["event_id"],)]
        asyncio.run(_dispatch(SMS, sink, store))
        assert len(sink.messages) == 1
    finally:
        store.close()


def test_same_legacy_id_for_another_number_cannot_drop_its_message(tmp_path):
    store = DeliveryStore(tmp_path / "events.sqlite3")
    sink = Sink()
    other = {**SMS, "account": "+85361234567", "message_key": "v1:other-number"}
    try:
        store.add_message(SMS)
        store.add(SMS["event_id"])
        assert not store.contains_message(other)
        asyncio.run(_dispatch(other, sink, store))
        assert sink.messages == [other]  # The wire event_id is unchanged.
        rows = store.connection.execute("SELECT event_id, account, message_key FROM messages ORDER BY rowid").fetchall()
        assert rows[0] == (SMS["event_id"], ACCOUNT, SMS["message_key"])
        assert len(rows) == 2 and rows[1][0].startswith("message:v1:")
        assert rows[1][1:] == (other["account"], other["message_key"])
        assert store.contains(rows[1][0])
        assert store.contains_message(other) and store.contains_message(SMS)
        asyncio.run(_dispatch(other, sink, store))
        assert sink.messages == [other]
    finally:
        store.close()


def test_colliding_delivery_does_not_mark_another_accounts_pending_message_sent(tmp_path):
    store = DeliveryStore(tmp_path / "events.sqlite3")
    sink = Sink()
    other = {**SMS, "account": "+85361234567", "message_key": "v1:other-number"}
    try:
        store.add_message(SMS)  # Stored, but its original delivery failed.
        asyncio.run(_dispatch(other, sink, store))
        assert not store.contains(SMS["event_id"])
        assert not store.contains_message(SMS)
        assert store.contains_message(other)
        asyncio.run(_dispatch(SMS, sink, store))
        assert [event["account"] for event in sink.messages] == [other["account"], ACCOUNT]
        assert store.connection.execute("SELECT count(*) FROM messages").fetchone() == (2,)
    finally:
        store.close()


def test_very_old_delivered_only_id_keeps_its_existing_unknown_owner_behavior(tmp_path):
    store = DeliveryStore(tmp_path / "events.sqlite3")
    sink = Sink()
    try:
        store.add(SMS["event_id"])
        asyncio.run(_dispatch(SMS, sink, store))
        assert sink.messages == []
        assert store.connection.execute("SELECT count(*) FROM messages").fetchone() == (0,)
    finally:
        store.close()

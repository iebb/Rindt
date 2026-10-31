import asyncio
import dataclasses
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from justcall import daemon
from justcall.bot import TelegramBot
from justcall.daemon import DeliveryStore, _deliver_pending_sms, _dispatch
from justcall.telegram import TelegramSink
from test_mobile import ACCOUNT, Writer, configuration, ringing


def telegram_config(tmp_path):
    config = configuration(tmp_path)
    return dataclasses.replace(config, api_id=123, api_key="synthetic-api", bot_token="synthetic-bot",
        target_user_id=30, allowed_user_ids=(10, 20),
        notifications=dataclasses.replace(config.notifications, message_telegram_bot=True, message_telegram_user=True))


@pytest.mark.parametrize("failure", ["bot", "user"])
def test_sms_retry_keeps_successful_recipient_receipts_across_restart(tmp_path, failure):
    async def exercise():
        config = telegram_config(tmp_path)
        requests = []
        async def request(method, payload):
            requests.append(payload["chat_id"])
            if failure == "bot" and payload["chat_id"] == 20 and requests.count(20) == 1:
                raise RuntimeError("temporary delivery failure")
            return {"ok": True}
        bot = TelegramBot("synthetic", (10, 20))
        bot._request = AsyncMock(side_effect=request)
        user = SimpleNamespace(send_message=AsyncMock(side_effect=[RuntimeError("offline"), None] if failure == "user" else None))
        path = tmp_path / "events.sqlite3"
        store = DeliveryStore(path)
        sink = TelegramSink.__new__(TelegramSink)
        sink.config, sink.ready, sink.bot, sink.client, sink.deliveries = config, True, bot, user, store
        event = {"type": "sms", "event_id": "retry", "account": ACCOUNT, "text": "synthetic"}
        try:
            await _dispatch(event, sink, store)
            assert not store.contains("retry")
            store.close()
            store = DeliveryStore(path)
            sink.deliveries = store
            await _deliver_pending_sms(sink, store)
            assert store.contains("retry") and not store.pending_messages()
            assert requests.count(10) == 1
            assert requests.count(20) == (2 if failure == "bot" else 1)
            assert user.send_message.await_count == (2 if failure == "user" else 1)
        finally:
            store.close()
    asyncio.run(exercise())


async def running_bridge(tmp_path, monkeypatch, sms):
    ready = asyncio.Event()
    audio = asyncio.Event()
    class Sink:
        def __init__(self, *_args): self.ready = False
        async def start(self): self.ready = True; ready.set()
        async def close(self): self.ready = False
        def attach_monitor(self, _writer): pass
        async def sms(self, event): return await sms(event)
        async def call_audio(self, _event): audio.set()
        async def status(self, _event): pass
        async def balance(self, _event): pass
        async def incoming_call(self, _event): pass
    class Process:
        returncode = None
        stdin = Writer()
        def __init__(self):
            self.stdout, self.stderr = asyncio.StreamReader(), asyncio.StreamReader()
            self.stderr.feed_eof()
        def terminate(self): self.returncode = 0
        def kill(self): self.returncode = 0
        async def wait(self): return 0
    process = Process()
    async def spawn(*_args, **_kwargs): return process
    monkeypatch.setattr(daemon, "TelegramSink", Sink)
    monkeypatch.setattr(daemon.asyncio, "create_subprocess_exec", spawn)
    task = asyncio.create_task(daemon.run(telegram_config(tmp_path)))
    await asyncio.wait_for(ready.wait(), 1)
    return task, process, audio


def test_slow_sms_delivery_does_not_block_monitor_audio(tmp_path, monkeypatch):
    async def exercise():
        started, release = asyncio.Event(), asyncio.Event()
        async def sms(_event):
            started.set()
            await release.wait()
            return True
        task, process, audio = await running_bridge(tmp_path, monkeypatch, sms)
        try:
            process.stdout.feed_data(json.dumps({"type": "sms", "event_id": "slow", "account": ACCOUNT}).encode() + b"\n")
            await asyncio.wait_for(started.wait(), 1)
            process.stdout.feed_data(json.dumps({"type": "call_audio", "account": ACCOUNT}).encode() + b"\n")
            await asyncio.wait_for(audio.wait(), 1)
            assert not release.is_set()
        finally:
            release.set()
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
    asyncio.run(exercise())


@pytest.mark.parametrize("exception", [False, True])
def test_failed_sms_retries_without_restarting_bridge(tmp_path, monkeypatch, exception):
    async def exercise():
        recovered = asyncio.Event()
        attempts = []
        async def sms(_event):
            attempts.append(True)
            if len(attempts) == 1:
                if exception:
                    raise RuntimeError("temporary delivery failure")
                return False
            recovered.set()
            return True
        monkeypatch.setattr(daemon, "SMS_RETRY_SECONDS", 0.01, raising=False)
        task, process, _ = await running_bridge(tmp_path, monkeypatch, sms)
        try:
            process.stdout.feed_data(json.dumps({"type": "sms", "event_id": "transient", "account": ACCOUNT}).encode() + b"\n")
            await asyncio.wait_for(recovered.wait(), 1)
            await asyncio.sleep(0)
            with daemon.sqlite3.connect(tmp_path / ".local/events.sqlite3") as db:
                assert db.execute("SELECT 1 FROM delivered WHERE event_id='transient'").fetchone()
            assert len(attempts) == 2 and not task.done()
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
    asyncio.run(exercise())


@pytest.mark.parametrize("same_id", [False, True])
def test_incoming_call_deduplicates_call_identity_instead_of_caller(tmp_path, same_id):
    async def exercise():
        sink = TelegramSink.__new__(TelegramSink)
        sink.ready, sink.config = True, telegram_config(tmp_path)
        sink.config = dataclasses.replace(sink.config, notifications=dataclasses.replace(sink.config.notifications, call_ios=False, call_telegram_user=True))
        sink._call_done, sink._last_call = {}, {}
        sink._call_tasks, sink._ended_calls = set(), set()
        sink._active_call_id = None
        sink.can_start_calls = lambda: True
        calls = []
        async def route(call_id, *_args, **_kwargs): calls.append(call_id)
        sink._route_call = route
        first = ringing("first")
        second = {**first, "peer": "+19999999999"} if same_id else ringing("second")
        await sink.incoming_call(first)
        await asyncio.sleep(0)
        await asyncio.sleep(0)
        await sink.incoming_call(second)
        await asyncio.sleep(0)
        await asyncio.sleep(0)
        assert calls == (["0:first"] if same_id else ["0:first", "0:second"])
    asyncio.run(exercise())

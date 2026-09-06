from __future__ import annotations

import asyncio
import contextlib
import json
import logging
import os
import pathlib
import sqlite3
from typing import Any

from .config import Config, validate_runtime
from .telegram import TelegramSink


log = logging.getLogger(__name__)


class DeliveryStore:
    def __init__(self, path) -> None:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.connection = sqlite3.connect(path)
        self.connection.execute(
            "CREATE TABLE IF NOT EXISTS delivered (event_id TEXT PRIMARY KEY, delivered_at TEXT DEFAULT CURRENT_TIMESTAMP)"
        )
        self.connection.execute(
            """CREATE TABLE IF NOT EXISTS messages (
                event_id TEXT PRIMARY KEY,
                account_index INTEGER NOT NULL,
                account TEXT NOT NULL,
                sender TEXT NOT NULL,
                text TEXT NOT NULL,
                received_at TEXT DEFAULT CURRENT_TIMESTAMP
            )"""
        )
        self.connection.commit()

    def contains(self, event_id: str) -> bool:
        return self.connection.execute(
            "SELECT 1 FROM delivered WHERE event_id = ?", (event_id,)
        ).fetchone() is not None

    def add(self, event_id: str) -> None:
        self.connection.execute(
            "INSERT OR IGNORE INTO delivered(event_id) VALUES (?)", (event_id,)
        )
        self.connection.commit()

    def add_message(self, event: dict[str, Any]) -> None:
        event_id = str(event.get("event_id") or "")
        if not event_id:
            return
        self.connection.execute(
            """INSERT OR IGNORE INTO messages
               (event_id, account_index, account, sender, text)
               VALUES (?, ?, ?, ?, ?)""",
            (
                event_id,
                int(event.get("account_index", -1)),
                str(event.get("account") or ""),
                str(event.get("sender") or ""),
                str(event.get("text") or ""),
            ),
        )
        self.connection.commit()

    def recent_messages(self, selector: str, limit: int) -> list[dict[str, Any]]:
        try:
            account_index = int(selector)
        except ValueError:
            account_index = -1
        rows = self.connection.execute(
            """SELECT account_index, account, sender, text, received_at
               FROM messages
               WHERE account_index = ? OR account = ?
               ORDER BY received_at DESC, rowid DESC
               LIMIT ?""",
            (account_index, selector, limit),
        ).fetchall()
        return [
            {
                "account_index": row[0],
                "account": row[1],
                "sender": row[2],
                "text": row[3],
                "received_at": row[4],
            }
            for row in rows
        ]

    def close(self) -> None:
        self.connection.close()


async def run(config: Config) -> None:
    validate_runtime(config)
    deliveries = DeliveryStore(config.session.parent / "events.sqlite3")
    sink = TelegramSink(config, deliveries)
    await sink.start()
    await _replay_pending(config.session.parent / "monitor-events.jsonl", sink, deliveries)
    diagnostic_args = []
    if probe_after := os.environ.get("JUSTCALL_PROBE_AFTER"):
        diagnostic_args = ["-probe-after", probe_after]
    process = await asyncio.create_subprocess_exec(
        str(config.monitor),
        "-accounts",
        str(config.accounts),
        "-ca",
        str(config.ca),
        *diagnostic_args,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
        stdin=asyncio.subprocess.PIPE,
    )
    assert process.stdin is not None
    sink.attach_monitor(process.stdin)
    stderr_task = asyncio.create_task(_log_stderr(process), name="monitor-stderr")
    try:
        assert process.stdout is not None
        async for line in process.stdout:
            try:
                event = json.loads(line)
                await _dispatch(event, sink, deliveries)
            except Exception:
                log.exception("failed to process monitor event")
        return_code = await process.wait()
        raise RuntimeError(f"JustCall monitor exited with status {return_code}")
    finally:
        if process.returncode is None:
            process.terminate()
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(process.wait(), 5)
        stderr_task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await stderr_task
        await sink.close()
        deliveries.close()


async def _log_stderr(process: asyncio.subprocess.Process) -> None:
    assert process.stderr is not None
    async for line in process.stderr:
        log.info("monitor: %s", line.decode(errors="replace").rstrip())


async def _dispatch(event: dict, sink: TelegramSink, deliveries: DeliveryStore) -> None:
    event_type = event.get("type")
    if event_type == "sms":
        event_id = str(event.get("event_id") or "")
        if event_id and deliveries.contains(event_id):
            return
        await sink.sms(event)
        if event_id:
            deliveries.add_message(event)
            deliveries.add(event_id)
    elif event_type == "call":
        await sink.incoming_call(event)
    elif event_type == "call_audio":
        await sink.call_audio(event)
    elif event_type in {"ready", "status"}:
        await sink.status(event)
    elif event_type == "balance":
        await sink.balance(event)


async def _replay_pending(path: pathlib.Path, sink: TelegramSink, deliveries: DeliveryStore) -> None:
    if not path.is_file():
        return
    with path.open("r", encoding="utf-8") as source:
        for line in source:
            try:
                event = json.loads(line)
                if event.get("type") in {"sms", "call"}:
                    await _dispatch(event, sink, deliveries)
            except Exception:
                log.exception("failed to replay buffered monitor event")
                raise
    path.unlink()

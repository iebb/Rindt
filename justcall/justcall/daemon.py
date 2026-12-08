from __future__ import annotations

import asyncio
import contextlib
import hashlib
import json
import logging
import os
import pathlib
import sqlite3
import time
from typing import Any

from .accounts import load_configured_account_document
from .config import Config, load_config, telegram_enabled, validate_runtime
from .mobile import MobileBackend
from .notifications import NotificationManager
from .telegram import TelegramSink, TelegramLoginRequired
from .web import WebAdmin


log = logging.getLogger(__name__)
BRIDGE_RESTART_DELAY = 5.0
SMS_RETRY_SECONDS = 30.0


async def serve(config_path: pathlib.Path) -> None:
    """Run the bridge and reload it after an authenticated web save."""
    while True:
        config = load_config(config_path)
        reload_requested = asyncio.Event()
        mobile = MobileBackend(config, on_accounts_saved=reload_requested.set) if getattr(getattr(config, "mobile", None), "enabled", False) else None
        admin = WebAdmin(config, reload_requested.set, mobile) if config.web.enabled else None
        if admin is not None:
            admin.calls_active = lambda: bool(mobile and (mobile.calls or mobile.outgoing or mobile.other_calls_active()))
        bridge: asyncio.Task[None] | None = None
        reloader: asyncio.Task[bool] | None = None
        try:
            if admin is not None:
                await admin.start()
            try:
                validate_runtime(config)
            except ValueError as error:
                if admin is None:
                    raise
                log.error("call bridge is stopped: %s", error)
                admin.set_account_connection_state("offline", "configuration_required")
                await reload_requested.wait()
                log.info("configuration saved; retrying call bridge")
                continue
            if admin is None:
                bridge = asyncio.create_task(run(config, mobile, admin), name="call-bridge")
                await bridge
                return
            reloader = asyncio.create_task(reload_requested.wait(), name="config-reload")
            while not reload_requested.is_set():
                bridge = asyncio.create_task(run(config, mobile, admin), name="call-bridge")
                done, _ = await asyncio.wait(
                    (bridge, reloader), return_when=asyncio.FIRST_COMPLETED
                )
                if reloader in done:
                    break
                try:
                    await bridge
                except Exception as error:
                    log.error("call bridge failed: %s; restarting in %.0fs", error, BRIDGE_RESTART_DELAY)
                    await _reset_mobile_bridge(mobile, admin)
                    with contextlib.suppress(asyncio.TimeoutError):
                        await asyncio.wait_for(reload_requested.wait(), BRIDGE_RESTART_DELAY)
                    # Keep the web server and its pending Telegram login alive
                    # while an unauthorized Telegram session is being repaired.
                    continue
                return
            log.info("configuration saved; reloading call bridge")
        finally:
            if reloader is not None:
                reloader.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await reloader
            if bridge is not None and not bridge.done():
                bridge.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await bridge
            if mobile is not None:
                await mobile.close()
            if admin is not None:
                await admin.close()


async def _reset_mobile_bridge(mobile: MobileBackend | None, admin: WebAdmin | None = None) -> None:
    """End state tied to the failed monitor while keeping mobile connections."""
    if admin is not None:
        admin.set_account_connection_state("offline", "bridge_stopped")
    if mobile is None:
        return
    mobile.writer = None
    mobile.account_sessions.monitor_changed()
    for task in list(mobile.voip_push_tasks):
        task.cancel()
    for event in list(mobile.calls.values()):
        await mobile.handle_event({**event, "state": "ended"})
    accounts = {value["account_index"]: account for account, value in mobile.accounts.items()}
    for index, request_id in list(mobile.outgoing):
        await mobile.handle_event({
            "type": "call", "state": "ended", "direction": "outgoing",
            "account_index": index, "account": accounts.get(index, ""),
            "request_id": request_id,
        })
    for index, account in accounts.items():
        await mobile.handle_event({
            "type": "status", "account_index": index, "account": account,
            "state": "offline", "error_code": "bridge_stopped",
            "error": "Jochen 通话连接已断开",
        })


class DeliveryStore:
    def __init__(self, path) -> None:
        self.sms_lock = asyncio.Lock()
        self.delivery_lock = asyncio.Lock()
        self.sms_pending = asyncio.Event()
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.connection = sqlite3.connect(path)
        self.connection.execute(
            "CREATE TABLE IF NOT EXISTS delivered (event_id TEXT PRIMARY KEY, delivered_at TEXT DEFAULT CURRENT_TIMESTAMP)"
        )
        self.connection.execute(
            """CREATE TABLE IF NOT EXISTS message_deliveries (
                event_id TEXT NOT NULL,
                destination TEXT NOT NULL,
                PRIMARY KEY (event_id, destination))"""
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
        columns = {row[1] for row in self.connection.execute("PRAGMA table_info(messages)")}
        if "message_key" not in columns:
            self.connection.execute("ALTER TABLE messages ADD COLUMN message_key TEXT")
        self.connection.execute(
            "CREATE INDEX IF NOT EXISTS messages_account_message_key ON messages(account, message_key) WHERE message_key IS NOT NULL"
        )
        self.connection.commit()

    def _message_storage_id(self, event: dict[str, Any]) -> str:
        event_id = str(event.get("event_id") or "")
        account = str(event.get("account") or "")
        previous = self.connection.execute(
            "SELECT account FROM messages WHERE event_id = ?", (event_id,),
        ).fetchone()
        if not account or previous is None or not previous[0] or previous[0] == account:
            return event_id
        # Only a proven cross-account collision gets a new storage ID. Keep
        # the old row and the provider-facing event_id untouched. Legacy events
        # without a stable key can still be namespaced by their explicit owner.
        key = str(event.get("message_key") or "") or event_id
        digest = hashlib.sha256((account + "\0" + key).encode()).hexdigest()
        return "message:v1:" + digest

    def contains_message(self, event: dict[str, Any]) -> bool:
        account = str(event.get("account") or "")
        message_key = str(event.get("message_key") or "")
        stored_id = self._message_storage_id(event)
        if stored_id and self.contains(stored_id):
            # For an old delivered-only ID there is no owner evidence, so keep
            # its old deduplication behavior. A known different owner is instead
            # checked through the namespaced ID above, never discarded globally.
            if account and message_key:
                self.connection.execute(
                    "UPDATE messages SET message_key = ? WHERE event_id = ? AND account = ? AND message_key IS NULL",
                    (message_key, stored_id, account),
                )
                self.connection.commit()
            return True
        if account and message_key:
            existing = self.connection.execute(
                """SELECT messages.event_id FROM messages
                   JOIN delivered ON delivered.event_id = messages.event_id
                   WHERE messages.account = ? AND messages.message_key = ? LIMIT 1""",
                (account, message_key),
            ).fetchone()
            if existing is not None:
                # The canonical row records ownership. Do not create unowned
                # raw-ID aliases in delivered, which could hide another number.
                return True
        return False

    def contains(self, event_id: str) -> bool:
        return self.connection.execute(
            "SELECT 1 FROM delivered WHERE event_id = ?", (event_id,)
        ).fetchone() is not None

    def has_message(self, event: dict[str, Any]) -> bool:
        return self.connection.execute(
            """SELECT 1 FROM messages WHERE event_id = ?
               OR (account = ? AND message_key = ?) LIMIT 1""",
            (self._message_storage_id(event), str(event.get("account") or ""),
             str(event.get("message_key") or "")),
        ).fetchone() is not None

    def add(self, event_id: str) -> None:
        self.connection.execute(
            "INSERT OR IGNORE INTO delivered(event_id) VALUES (?)", (event_id,)
        )
        self.connection.commit()

    def add_message(self, event: dict[str, Any]) -> str:
        event_id = str(event.get("event_id") or "")
        if not event_id:
            return ""
        account = str(event.get("account") or "")
        message_key = str(event.get("message_key") or "") or None
        stored_id = self._message_storage_id(event)
        if account and message_key:
            existing = self.connection.execute(
                "SELECT event_id FROM messages WHERE account = ? AND message_key = ? ORDER BY rowid LIMIT 1",
                (account, message_key),
            ).fetchone()
            if existing is not None:
                return str(existing[0])
        self.connection.execute(
            """INSERT OR IGNORE INTO messages
               (event_id, account_index, account, sender, text, message_key)
               VALUES (?, ?, ?, ?, ?, ?)""",
            (stored_id, int(event.get("account_index", -1)), account,
             str(event.get("sender") or ""), str(event.get("text") or ""), message_key),
        )
        if account and message_key:
            self.connection.execute(
                "UPDATE messages SET message_key = ? WHERE event_id = ? AND account = ? AND message_key IS NULL",
                (message_key, stored_id, account),
            )
        self.connection.commit()
        return stored_id

    def delivered_to(self, event_id: str, destination: str) -> bool:
        return self.connection.execute(
            "SELECT 1 FROM message_deliveries WHERE event_id = ? AND destination = ?",
            (event_id, destination),
        ).fetchone() is not None

    def mark_delivered_to(self, event_id: str, destination: str) -> None:
        self.connection.execute(
            "INSERT OR IGNORE INTO message_deliveries VALUES (?, ?)", (event_id, destination),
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

    def pending_messages(self) -> list[dict[str, Any]]:
        rows = self.connection.execute(
            """SELECT m.event_id, m.account_index, m.account, m.sender, m.text, m.message_key
               FROM messages m LEFT JOIN delivered d ON d.event_id = m.event_id
               WHERE d.event_id IS NULL ORDER BY m.rowid"""
        ).fetchall()
        return [dict(zip(("event_id", "account_index", "account", "sender", "text", "message_key"), row), type="sms") for row in rows]

    def close(self) -> None:
        self.connection.close()


class _NoTelegramSink:
    """Keep the same dispatch path when Jochen is used only by iOS."""

    def attach_monitor(self, _writer) -> None:
        pass

    async def start(self) -> None:
        pass

    async def close(self) -> None:
        pass

    async def sms(self, _event) -> bool:
        return True

    incoming_call = call_audio = status = balance = sms


async def run(config: Config, mobile: MobileBackend | None = None, admin: WebAdmin | None = None) -> None:
    validate_runtime(config)
    _, accounts = load_configured_account_document(config.accounts)
    if not accounts:
        # Keep the web/mobile API alive. Importing an account requests a reload
        # and cancels this idle bridge; the new bridge then starts the monitor.
        log.info("No Rindt accounts configured; waiting for an account upload")
        await asyncio.Event().wait()
        return
    deliveries = DeliveryStore(config.session.parent / "events.sqlite3")
    sink = TelegramSink(config, deliveries) if telegram_enabled(config) else _NoTelegramSink()
    if isinstance(sink, TelegramSink):
        if mobile is not None:
            mobile.other_calls_active = lambda: sink.call_in_progress
            if config.notifications.record_unanswered:
                mobile.on_unanswered = sink.incoming_call
        sink.can_start_calls = lambda: sink.ready and not (mobile and mobile.reloading) and not (admin and admin.reloading)
    if admin is not None:
        admin.calls_active = lambda: bool(
            (mobile and (mobile.calls or mobile.outgoing))
            or (isinstance(sink, TelegramSink) and sink.call_in_progress)
        )
    notifications = NotificationManager(config.bark, config.notifications)
    process: asyncio.subprocess.Process | None = None
    stderr_task: asyncio.Task[None] | None = None
    telegram_task: asyncio.Task[None] | None = None
    sms_task: asyncio.Task[None] | None = None
    try:
        await notifications.start()
        if mobile is not None:
            await mobile.start()
        has_telegram = isinstance(sink, TelegramSink)
        await _replay_pending(
            config.session.parent / "monitor-events.jsonl",
            sink, deliveries, notifications, mobile, defer_sms=has_telegram,
        )
        if has_telegram:
            if admin is not None:
                admin.telegram_state = "connecting"
            telegram_task = asyncio.create_task(_start_telegram(sink, deliveries, admin), name="telegram-connect")
            sms_task = asyncio.create_task(_sms_delivery_loop(sink, deliveries), name="telegram-sms")
        elif admin is not None:
            admin.telegram_state = "disabled"
        diagnostic_args = []
        if probe_after := os.environ.get("JOCHEN_PROBE_AFTER") or os.environ.get(
            "JUSTCALL_PROBE_AFTER"
        ):
            diagnostic_args = ["-probe-after", probe_after]
        if mobile is not None:
            diagnostic_args += ["-ownership-state", str(mobile.account_sessions.path), "-yield-on-disconnect"]
        process_environment = os.environ.copy()
        if config.verbose:
            process_environment["JOCHEN_VERBOSE"] = "1"
        if admin is not None:
            admin.set_account_connection_state("connecting")
        process = await asyncio.create_subprocess_exec(
            str(config.monitor),
            "-accounts",
            str(config.accounts),
            "-ca",
            str(config.ca),
            "-keepalive-interval",
            f"{config.keepalive_interval_seconds}s",
            "-keepalive-timeout",
            f"{config.keepalive_timeout_seconds}s",
            *diagnostic_args,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            stdin=asyncio.subprocess.PIPE,
            env=process_environment,
        )
        assert process.stdin is not None
        sink.attach_monitor(process.stdin)
        if mobile is not None:
            mobile.attach_monitor(process.stdin)
            # A complete JSON line from either producer must stay contiguous.
            if isinstance(sink, TelegramSink):
                sink._monitor_lock = mobile.writer_lock
        stderr_task = asyncio.create_task(_log_stderr(process), name="monitor-stderr")
        assert process.stdout is not None
        async for line in process.stdout:
            try:
                event = json.loads(line)
                await _dispatch(event, sink, deliveries, notifications, mobile, admin,
                                defer_sms=has_telegram)
            except Exception:
                log.exception("failed to process monitor event")
        return_code = await process.wait()
        raise RuntimeError(f"Jochen monitor exited with status {return_code}")
    finally:
        if sms_task is not None:
            sms_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await sms_task
        if telegram_task is not None:
            telegram_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await telegram_task
        if mobile is not None:
            mobile.writer = None
            mobile.account_sessions.monitor_changed()
        if process is not None and process.returncode is None:
            process.terminate()
            try:
                await asyncio.wait_for(process.wait(), 5)
            except asyncio.TimeoutError:
                process.kill()
                await process.wait()
        if stderr_task is not None:
            stderr_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await stderr_task
        await notifications.close()
        await sink.close()
        deliveries.close()


async def _start_telegram(sink, deliveries, admin) -> None:
    """Telegram readiness is independent of the provider monitor and iOS."""
    try:
        await asyncio.wait_for(sink.start(), 20)
    except TelegramLoginRequired:
        if admin is not None:
            admin.telegram_state = "login_required"
        log.warning("Telegram is waiting for web login; iOS and provider monitoring continue")
        with contextlib.suppress(Exception):
            await sink.close()
        return
    except Exception as error:
        if admin is not None:
            admin.telegram_state = "failed"
        log.warning("Telegram connection failed (%s); iOS and provider monitoring continue", type(error).__name__)
        with contextlib.suppress(Exception):
            await sink.close()
        return
    if admin is not None:
        admin.telegram_state = "online"
    deliveries.sms_pending.set()


async def _sms_delivery_loop(sink, deliveries: DeliveryStore) -> None:
    retry_at: dict[str, float] = {}
    while True:
        deliveries.sms_pending.clear()
        try:
            await _deliver_pending_sms(sink, deliveries, retry_at=retry_at)
        except Exception as error:
            log.warning("Telegram SMS retry failed: %s", type(error).__name__)
        try:
            await asyncio.wait_for(deliveries.sms_pending.wait(), SMS_RETRY_SECONDS)
        except asyncio.TimeoutError:
            pass


async def _deliver_pending_sms(sink, deliveries: DeliveryStore, *, retry_at: dict[str, float] | None = None) -> None:
    # Network delivery never holds the ingestion lock or the monitor reader.
    if not getattr(sink, "ready", True):
        return
    pending = deliveries.pending_messages()
    if retry_at is not None:
        current = {event["event_id"] for event in pending}
        for identifier in list(retry_at):
            if identifier not in current:
                retry_at.pop(identifier)
    for event in pending:
        identifier = event["event_id"]
        async with deliveries.delivery_lock:
            if deliveries.contains_message(event):
                continue
            if retry_at is not None and retry_at.get(identifier, 0) > time.monotonic():
                continue
            try:
                delivered = await sink.sms(event)
            except Exception as error:
                log.warning("Telegram SMS delivery failed: %s", type(error).__name__)
                delivered = False
            if delivered:
                deliveries.add(identifier)
                if retry_at is not None:
                    retry_at.pop(identifier, None)
            elif retry_at is not None:
                retry_at[identifier] = time.monotonic() + SMS_RETRY_SECONDS


async def _log_stderr(process: asyncio.subprocess.Process) -> None:
    assert process.stderr is not None
    async for line in process.stderr:
        log.info("monitor: %s", line.decode(errors="replace").rstrip())


async def _dispatch(
    event: dict,
    sink: TelegramSink,
    deliveries: DeliveryStore,
    notifications: NotificationManager | None = None,
    mobile: MobileBackend | None = None,
    admin: WebAdmin | None = None,
    *,
    defer_sms: bool = False,
) -> None:
    event_type = event.get("type")
    if admin is not None:
        admin.handle_account_event(event)
    if mobile is not None and mobile.reloading and event_type in {"call", "call_audio"}:
        return
    if event_type == "sms":
        async with deliveries.sms_lock:
            if deliveries.contains_message(event):
                return
            seen = deliveries.has_message(event)
            stored_id = deliveries.add_message(event)
            if not seen:
                if notifications is not None:
                    notifications.enqueue(event)
                if mobile is not None:
                    await mobile.handle_event(event)
        if defer_sms:
            deliveries.sms_pending.set()
            return
        async with deliveries.delivery_lock:
            if not deliveries.contains_message(event) and await sink.sms(event) and stored_id:
                deliveries.add(stored_id)
    elif event_type == "call":
        if notifications is not None:
            notifications.enqueue(event)
        handled = await mobile.handle_event(event) if mobile is not None else False
        if not handled:
            await sink.incoming_call(event)
    elif event_type == "call_media":
        if mobile is not None:
            await mobile.handle_event(event)
    elif event_type == "call_audio":
        handled = await mobile.handle_event(event) if mobile is not None else False
        if not handled:
            await sink.call_audio(event)
    elif event_type in {"ready", "status"}:
        if mobile is not None:
            await mobile.handle_event(event)
        await sink.status(event)
    elif event_type in {"auth", "account_control"}:
        if mobile is not None:
            await mobile.handle_event(event)
        if event_type == "account_control":
            await sink.status(event)
    elif event_type == "balance":
        if mobile is not None:
            await mobile.handle_event(event)
        await sink.balance(event)


async def _replay_pending(
    path: pathlib.Path,
    sink: TelegramSink,
    deliveries: DeliveryStore,
    notifications: NotificationManager | None = None,
    mobile: MobileBackend | None = None,
    *,
    defer_sms: bool = False,
) -> None:
    if not path.is_file():
        return
    with path.open("r", encoding="utf-8") as source:
        for line_number, line in enumerate(source, start=1):
            try:
                event = json.loads(line)
            except ValueError:
                # The old monitor may have stopped midway through an append.
                log.warning("Skipping unreadable buffered monitor event at line %d", line_number)
                continue
            try:
                # Calls belong to the monitor session that emitted them; replaying
                # a stale invitation would ring a phone with nothing to answer.
                if isinstance(event, dict) and event.get("type") == "sms":
                    await _dispatch(event, sink, deliveries, notifications, mobile, defer_sms=defer_sms)
            except Exception:
                log.exception("failed to replay buffered monitor event")
                raise
    path.unlink()

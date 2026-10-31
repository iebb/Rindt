from __future__ import annotations

import asyncio
import base64
import contextlib
import html
import io
import json
import logging
import math
import secrets
import struct
import time
import wave
from collections.abc import Callable
from typing import Any

from telethon import TelegramClient

from ntgcalls import TelegramServerError
from pytgcalls import filters as call_filters
from pytgcalls import PyTgCalls
from pytgcalls.exceptions import CallBusy, CallDeclined, CallDiscarded, NotInCallError, TimedOutAnswer
from pytgcalls.types import (
    CallConfig,
    ChatUpdate,
    Device,
    Direction,
    ExternalMedia,
    MediaStream,
    RecordStream,
    StreamFrames,
)
from pytgcalls.types.raw import AudioParameters

from .config import Config
from .account_routes import configured_routes
from .bot import TelegramBot


class TelegramLoginRequired(RuntimeError):
    pass


log = logging.getLogger(__name__)
AUDIO = AudioParameters(bitrate=48_000, channels=1)
TELEGRAM_FRAME_BYTES = 960
TELEGRAM_FRAME_SECONDS = 0.01
TELEGRAM_BUFFER_LIMIT = 48_000 * 2 * 2


class _AudioMeter:
    """Aggregate PCM levels; never retain or log audio samples."""

    def __init__(self) -> None:
        self.frames = self.bytes = self.signal_frames = self.peak = 0
        self.squares = 0

    def add(self, pcm: bytes) -> None:
        if not pcm or len(pcm) % 2:
            return
        peak = 0
        for (sample,) in struct.iter_unpack("<h", pcm):
            peak = max(peak, abs(sample))
            self.squares += sample * sample
        self.frames += 1
        self.bytes += len(pcm)
        self.signal_frames += int(peak > 32)  # PCMA digital silence is +/-8.
        self.peak = max(self.peak, peak)

    @property
    def rms(self) -> int:
        return int(math.sqrt(self.squares / (self.bytes // 2))) if self.bytes else 0


class TelegramSink:
    def __init__(self, config: Config, deliveries: Any) -> None:
        self.config = config
        self.ready = False
        self.deliveries = deliveries
        self.can_start_calls: Callable[[], bool] = lambda: True
        self.bot = TelegramBot(config.bot_token, config.allowed_user_ids)
        self.client = TelegramClient(
            str(config.session),
            config.api_id,
            config.api_key,
        )
        self.calls = PyTgCalls(self.client)
        self._account_status: dict[int, tuple[str, str]] = {}
        self._incoming_routes = configured_routes(config)
        self._account_balances: dict[int, str] = {}
        self._awaiting_dial_number: set[int] = set()
        self._dial_choices: dict[str, tuple[int, str, float]] = {}
        self._outgoing_pending: dict[str, dict[str, Any]] = {}
        self._monitor_input: asyncio.StreamWriter | None = None
        self._monitor_lock = asyncio.Lock()
        self._call_lock = asyncio.Lock()
        self._last_call: dict[tuple[int, str], float] = {}
        self._call_tasks: set[asyncio.Task[None]] = set()
        self._call_done: dict[str, asyncio.Event] = {}
        self._call_modes: dict[str, str] = {}
        self._call_accounts: dict[str, int] = {}
        self._recordings: dict[str, bytearray] = {}
        self._ended_calls: set[str] = set()
        self._active_call_id: str | None = None
        self._telegram_connected = False
        self._playback_buffer = bytearray()
        self._playback_task: asyncio.Task[None] | None = None
        self._pstn_connected = False
        self._reset_audio_diagnostics()

    @property
    def call_in_progress(self) -> bool:
        return self._active_call_id is not None or any(not task.done() for task in self._call_tasks)

    @staticmethod
    def _call_key(account_index: int, call_id: str) -> str:
        return f"{account_index}:{call_id}"

    def _account_route(self, account_index: int, account: str = "") -> str:
        if not account:
            account = getattr(self, "_account_status", {}).get(account_index, ("", ""))[0]
        return getattr(self, "_incoming_routes", {}).get(account, "telegram" if self.config.notifications.call_telegram_user else "ios" if self.config.notifications.call_ios else "none")

    def _telegram_calls_enabled(self) -> bool:
        return self.config.notifications.call_telegram_user or "telegram" in getattr(self, "_incoming_routes", {}).values()

    async def start(self) -> None:
        await self.client.connect()
        if not await self.client.is_user_authorized():
            raise TelegramLoginRequired("Telegram login is required")
        await self.client.get_dialogs()
        await self.client.get_input_entity(self.config.target_user_id)
        await self.calls.start()
        remote_audio = (
            call_filters.chat(self.config.target_user_id)
            & call_filters.stream_frame(
                directions=Direction.INCOMING,
                devices=Device.MICROPHONE,
            )
        )
        hangup = (
            call_filters.chat(self.config.target_user_id)
            & call_filters.chat_update(ChatUpdate.Status.LEFT_CALL)
        )
        self.calls.add_handler(self._on_remote_audio, remote_audio)
        self.calls.add_handler(self._on_telegram_hangup, hangup)
        await self.bot.start(self._handle_bot_command)
        self.ready = True

    def attach_monitor(self, writer: asyncio.StreamWriter) -> None:
        self._monitor_input = writer

    async def close(self) -> None:
        self.ready = False
        for task in self._call_tasks:
            task.cancel()
        if self._call_tasks:
            await asyncio.gather(*self._call_tasks, return_exceptions=True)
        await self.bot.close()
        with contextlib.suppress(Exception):
            await self.client.disconnect()

    async def sms(self, event: dict[str, Any]) -> bool:
        if not self.ready:
            return False
        delivered = True
        identifier = self.deliveries.add_message(event)
        account = html.escape(str(event.get("account") or event.get("account_index", "Unknown account")))
        sender = html.escape(str(event.get("sender") or "Unknown sender"))
        text = html.escape(str(event.get("text") or ""))
        if self.config.notifications.message_telegram_bot:
            for target in self.config.allowed_user_ids:
                destination = f"telegram-bot:{target}"
                if self.deliveries.delivered_to(identifier, destination):
                    continue
                try:
                    await self.bot.send_message(
                        f"<b>Incoming SMS</b>\nAccount: <code>{account}</code>\nFrom: <code>{sender}</code>\n\n{text}",
                        chat_id=target,
                    )
                except RuntimeError:
                    delivered = False
                    log.warning("Telegram bot SMS notification failed")
                else:
                    self.deliveries.mark_delivered_to(identifier, destination)
        if self.config.notifications.message_telegram_user:
            destination = f"telegram-user:{self.config.target_user_id}"
            if not self.deliveries.delivered_to(identifier, destination):
                try:
                    await self.client.send_message(
                        self.config.target_user_id,
                        f"收到短信\n账户：{html.unescape(account)}\n来自：{html.unescape(sender)}\n\n{html.unescape(text)}",
                    )
                except Exception:
                    delivered = False
                    log.warning("Telegram user SMS notification failed")
                else:
                    self.deliveries.mark_delivered_to(identifier, destination)
        return delivered

    async def incoming_call(self, event: dict[str, Any]) -> None:
        if not self.ready:
            return
        if event.get("direction") == "outgoing":
            await self._outgoing_call_event(event)
            return
        account_index = int(event.get("account_index", -1))
        account = html.escape(str(event.get("account") or account_index))
        peer = str(event.get("peer") or "Unknown caller")
        raw_id = str(event.get("call_id") or "")
        call_id = self._call_key(account_index, raw_id)
        state = str(event.get("state") or "ringing")
        if not raw_id:
            return
        if state == "ended":
            done = self._call_done.get(call_id)
            if done is not None:
                done.set()
            else:
                self._ended_calls.add(call_id)
            return
        if state == "connected" and call_id == self._active_call_id:
            self._pstn_connected = True
            return
        if state != "ringing":
            return
        if not self.can_start_calls():
            return
        if self.call_in_progress:
            return  # Never queue a stale second invitation behind an active call.
        key = (account_index, raw_id)
        now = time.monotonic()
        self._last_call = {identity: at for identity, at in self._last_call.items() if now - at < 60}
        if key in self._last_call:
            return
        self._last_call[key] = now
        route = self._account_route(account_index, str(event.get("account") or ""))
        record_only = event.get("record_only") is True or route == "none"
        if route == "ios" and not record_only:
            return
        if record_only and not self.config.notifications.record_unanswered:
            return
        task = asyncio.create_task(
            self._route_call(call_id, account_index, account, peer, record_only=record_only),
            name=f"telegram-call-{call_id}",
        )
        self._call_tasks.add(task)
        task.add_done_callback(self._call_tasks.discard)

    async def call_audio(self, event: dict[str, Any]) -> None:
        if not self.ready:
            return
        call_id = self._call_key(int(event.get("account_index", -1)), str(event.get("call_id") or ""))
        try:
            pcm = base64.b64decode(str(event.get("audio") or ""), validate=True)
        except ValueError:
            self._audio_drops["invalid_provider"] = self._audio_drops.get("invalid_provider", 0) + 1
            return
        if not pcm or len(pcm) % 2:
            return
        mode = self._call_modes.get(call_id)
        if mode == "voicemail":
            self._recordings.setdefault(call_id, bytearray()).extend(pcm)
            return
        if call_id != self._active_call_id or not self._telegram_connected:
            self._audio_drops["inactive_provider"] = self._audio_drops.get("inactive_provider", 0) + 1
            return
        meter = self._audio_meter("provider")
        meter.add(pcm)
        self._last_provider_audio_at = time.monotonic()
        self._playback_buffer.extend(_upsample_8k_to_48k(pcm))
        if len(self._playback_buffer) > TELEGRAM_BUFFER_LIMIT:
            self._playback_dropped_bytes += len(self._playback_buffer) - TELEGRAM_BUFFER_LIMIT
            del self._playback_buffer[:-TELEGRAM_BUFFER_LIMIT]
        if meter.frames == 1 or meter.frames % 250 == 0:
            log.info(
                "Telegram provider audio account=%s frames=%d signal=%d peak=%d rms=%d buffered_ms=%.1f dropped_bytes=%d",
                self._call_accounts.get(call_id), meter.frames, meter.signal_frames, meter.peak, meter.rms,
                len(self._playback_buffer) / 96, self._playback_dropped_bytes,
            )

    async def status(self, event: dict[str, Any]) -> None:
        account_index = int(event.get("account_index", -1))
        account = str(event.get("account") or account_index)
        error = str(event.get("error") or "")
        state = "online" if event.get("type") == "ready" else event.get("state")
        if state == "rejected":
            return
        if state == "resuming":
            state = "connecting"
        self._account_status[account_index] = (account, state or ("reconnecting" if error else "online"))
        if not error:
            return
        log.warning(
            "account %s: %s",
            account_index,
            error,
        )

    async def balance(self, event: dict[str, Any]) -> None:
        account_index = int(event.get("account_index", -1))
        remaining = str(event.get("remaining_minutes") or "")
        if remaining:
            self._account_balances[account_index] = remaining
        elif event.get("error"):
            self._account_balances.setdefault(account_index, "unavailable")

    async def _handle_bot_command(self, text: str, user_id: int) -> str | dict[str, Any] | None:
        if text.startswith("callback:"):
            return await self._handle_bot_callback(text.removeprefix("callback:"), user_id)
        parts = text.split()
        command = parts[0].split("@", 1)[0].lower() if text.startswith("/") else ""
        if (command == "/dial" or (not command and user_id in self._awaiting_dial_number)) and not self._telegram_calls_enabled():
            self._awaiting_dial_number.discard(user_id)
            return self._response("Telegram calling is disabled.")
        if command in {"/start", "/help"}:
            return self._home_response()
        if command == "/status":
            return self._status_response()
        if command == "/dial":
            if user_id != self.config.target_user_id:
                return "Live dialing is available only to the configured Telegram call target."
            if len(parts) < 2:
                self._awaiting_dial_number.add(user_id)
                return self._response("Send the destination in E.164 format, for example <code>+442071234567</code>.")
            return self._dial_account_response(user_id, parts[1])
        if command == "/messages":
            if len(parts) < 2:
                return "Usage: <code>/messages &lt;account-index|number&gt; [limit]</code>"
            limit = 10
            if len(parts) > 2:
                try:
                    limit = max(1, min(20, int(parts[2])))
                except ValueError:
                    return "The message limit must be a number from 1 to 20."
            return self._messages_response(parts[1], limit)
        if user_id in self._awaiting_dial_number:
            self._awaiting_dial_number.discard(user_id)
            return self._dial_account_response(user_id, text)
        return None

    async def _handle_bot_callback(self, data: str, user_id: int) -> str | dict[str, Any]:
        if (data == "menu:dial" or data.startswith("dial:")) and not self._telegram_calls_enabled():
            return self._response("Telegram calling is disabled.")
        if data == "menu:home":
            return self._home_response()
        if data == "menu:status":
            return self._status_response()
        if data == "menu:dial":
            if user_id != self.config.target_user_id:
                return "Live dialing is available only to the configured Telegram call target."
            self._awaiting_dial_number.add(user_id)
            return self._response("Send the destination in E.164 format, for example <code>+442071234567</code>.")
        if data == "menu:messages":
            buttons = [
                [(f"Account {index}", f"messages:{index}")]
                for index in sorted(self._account_status)
            ]
            return self._response("Choose an account to view recent SMS.", buttons)
        if data.startswith("messages:"):
            return self._messages_response(data.split(":", 1)[1], 10)
        if data.startswith("dial:"):
            if not self.can_start_calls():
                return self._response("Jochen is updating accounts. Try again shortly.")
            parts = data.split(":")
            if len(parts) != 3:
                return self._response("This dial request is invalid.")
            nonce, account_text = parts[1], parts[2]
            choice = self._dial_choices.pop(nonce, None)
            if choice is None or choice[0] != user_id or choice[2] < time.monotonic():
                return self._response("This dial request has expired. Start again with /dial.")
            try:
                account_index = int(account_text)
            except ValueError:
                return self._response("This dial request is invalid.")
            if self._call_lock.locked() or self.call_in_progress:
                return self._response("Another call is already active.")
            if self._account_status.get(account_index, ("", ""))[1] != "online" or self._account_route(account_index) != "telegram":
                return self._response("This account is not available for Telegram calling.")
            task = asyncio.create_task(
                self._dial_outgoing(user_id, account_index, choice[1]),
                name=f"outgoing-call-{nonce}",
            )
            self._call_tasks.add(task)
            task.add_done_callback(self._call_tasks.discard)
            return self._response("Calling your Telegram account before dialing the destination...")
        return self._home_response()

    def _home_response(self) -> dict[str, Any]:
        return self._response(
            "<b>Jochen</b>\nChoose an action or use /dial, /status, and /messages.",
            [
                [("Dial a number", "menu:dial")],
                [("Account status", "menu:status"), ("Recent SMS", "menu:messages")],
            ],
        )

    def _status_response(self) -> dict[str, Any]:
        if not self._account_status:
            return self._response("<b>Account status</b>\nWaiting for monitor status.")
        lines = ["<b>Account status</b>"]
        for index, (account, state) in sorted(self._account_status.items()):
            remaining = html.escape(self._account_balances.get(index, "loading"))
            lines.append(
                f"<code>{index}</code> <code>{html.escape(account)}</code>: "
                f"{html.escape(state)}, {remaining} min"
            )
        return self._response("\n".join(lines))

    def _dial_account_response(self, user_id: int, number: str) -> dict[str, Any]:
        number = number.strip()
        if not _is_e164(number):
            return self._response("Use E.164 format beginning with <code>+</code> and the country code.")
        nonce = secrets.token_urlsafe(6)
        self._dial_choices[nonce] = (user_id, number, time.monotonic() + 300)
        buttons = []
        for index, (account, state) in sorted(self._account_status.items()):
            if state != "online" or self._account_route(index, account) != "telegram":
                continue
            remaining = self._account_balances.get(index, "unknown")
            buttons.append([(f"Account {index} - {account} - {remaining} min", f"dial:{nonce}:{index}")])
        if not buttons:
            return self._response("No accounts are currently online.")
        return self._response("Choose the account to place the call.", buttons)

    def _messages_response(self, selector: str, limit: int) -> dict[str, Any]:
        rows = self.deliveries.recent_messages(selector, limit)
        if not rows:
            return self._response("No stored messages were found for that account.")
        lines = [f"<b>Recent SMS for {html.escape(selector)}</b>"]
        for row in rows:
            message = html.escape(str(row["text"]))
            sender = html.escape(str(row["sender"]) or "Unknown sender")
            received = html.escape(str(row["received_at"]))
            entry = f"\n<code>{received}</code> from <code>{sender}</code>\n{message}"
            if len("\n".join(lines)) + len(entry) > 3900:
                lines.append("\n... additional messages omitted")
                break
            lines.append(entry)
        return self._response("\n".join(lines))

    @staticmethod
    def _response(text: str, buttons: list[list[tuple[str, str]]] | None = None) -> dict[str, Any]:
        return {"text": text, "buttons": buttons or [[("Back", "menu:home")]]}

    async def _route_call(self, call_id: str, account_index: int, account: str, peer: str, *, record_only: bool = False) -> None:
        async with self._call_lock:
            if call_id in self._ended_calls:
                self._ended_calls.discard(call_id)
                return
            target = self.config.target_user_id
            done = asyncio.Event()
            self._call_done[call_id] = done
            self._call_accounts[call_id] = account_index
            self._active_call_id = call_id
            try:
                if not record_only:
                    outcome = await self._connect_telegram(target, call_id, done)
                else:
                    outcome = await self._wait_for_voicemail(done)
                if outcome == "source_ended":
                    return
                if outcome == "unanswered":
                    return
                if outcome == "voicemail":
                    self._call_modes[call_id] = "voicemail"
                    self._recordings[call_id] = bytearray()
                    await self._send_monitor_command(call_id, account_index, "answer_call", mode="voicemail")
                    await done.wait()
                    await self._send_recording(call_id, account, peer)
                    return

                self._telegram_connected = True
                self._call_modes[call_id] = "bridge"
                self._start_playback(target, call_id)
                await self._send_monitor_command(call_id, account_index, "answer_call", mode="bridge")
                await done.wait()
            except Exception as error:
                log.exception("Telegram call bridge failed in active phase: %s", type(error).__name__)
            finally:
                await self._stop_playback()
                self._telegram_connected = False
                with contextlib.suppress(Exception):
                    await self.calls.leave_call(target)
                self._call_done.pop(call_id, None)
                self._call_modes.pop(call_id, None)
                self._call_accounts.pop(call_id, None)
                self._recordings.pop(call_id, None)
                if self._active_call_id == call_id:
                    self._active_call_id = None

    async def _dial_outgoing(self, user_id: int, account_index: int, number: str) -> None:
        async with self._call_lock:
            if self._account_route(account_index) != "telegram" or not self.can_start_calls():
                return
            if account_index in getattr(self, "_account_status", {}) and self._account_status[account_index][1] != "online":
                return
            target = self.config.target_user_id
            request_id = secrets.token_urlsafe(12)
            call_key = self._call_key(account_index, request_id)
            done = asyncio.Event()
            account = html.escape(
                self._account_status.get(account_index, (str(account_index), "unknown"))[0]
            )
            self._outgoing_pending[request_id] = {
                "done": done,
                "user_id": user_id,
                "account_index": account_index,
                "account": account,
                "number": number,
                "call_id": call_key,
            }
            self._call_done[call_key] = done
            self._call_modes[call_key] = "bridge"
            self._call_accounts[call_key] = account_index
            self._recordings[call_key] = bytearray()
            self._active_call_id = call_key
            try:
                outcome = await self._connect_telegram(target, call_key, done)
                if outcome != "connected":
                    await self.bot.send_message("Dial cancelled because the Telegram call was not answered.", chat_id=user_id)
                    return
                self._telegram_connected = True
                self._start_playback(target, call_key)
                await self._send_monitor_command(
                    request_id,
                    account_index,
                    "dial_call",
                    request_id=request_id,
                    number=number,
                )
                # Call setup has its own deadline in the monitor. Once connected,
                # either participant's hangup owns the bridge lifetime.
                await done.wait()
                call_id = str(self._outgoing_pending.get(request_id, {}).get("call_id") or request_id)
                await self._send_recording(call_id, account, number)
            except Exception as error:
                log.exception("Outgoing Telegram call bridge failed: %s", type(error).__name__)
                with contextlib.suppress(Exception):
                    await self.bot.send_message("The outgoing call failed.", chat_id=user_id)
            finally:
                await self._stop_playback()
                self._telegram_connected = False
                with contextlib.suppress(Exception):
                    await self.calls.leave_call(target)
                context = self._outgoing_pending.pop(request_id, {})
                call_id = str(context.get("call_id") or request_id)
                for key in {call_key, call_id}:
                    self._call_done.pop(key, None)
                    self._call_modes.pop(key, None)
                    self._call_accounts.pop(key, None)
                    self._recordings.pop(key, None)
                if self._active_call_id in {call_key, call_id}:
                    self._active_call_id = None

    async def _outgoing_call_event(self, event: dict[str, Any]) -> None:
        request_id = str(event.get("request_id") or "")
        context = self._outgoing_pending.get(request_id)
        if context is None:
            return
        if int(event.get("account_index", -1)) != context["account_index"]:
            return
        state = str(event.get("state") or "")
        log.info("Outgoing provider event: account=%s state=%s", context["account_index"], state)
        raw_id = str(event.get("call_id") or "")
        call_id = self._call_key(context["account_index"], raw_id)
        user_id = int(context["user_id"])
        if state == "dialing" and raw_id and raw_id != "0":
            old_id = str(context["call_id"])
            context["call_id"] = call_id
            for mapping in (self._call_done, self._call_modes, self._call_accounts, self._recordings):
                if old_id in mapping:
                    mapping[call_id] = mapping.pop(old_id)
            if self._active_call_id == old_id:
                self._active_call_id = call_id
            await self.bot.send_message("Dialing the destination...", chat_id=user_id)
            return
        if state == "ringing":
            await self.bot.send_message("The destination is ringing.", chat_id=user_id)
            return
        if state == "connected":
            self._pstn_connected = True
            await self.bot.send_message("The outgoing call is connected.", chat_id=user_id)
            return
        if state in {"ended", "dial_rejected", "prepare_dial", "media_connect", "media_closed"}:
            if state != "ended":
                await self.bot.send_message("The outgoing call could not be completed.", chat_id=user_id)
            context["done"].set()

    async def _connect_telegram(self, target: int, call_id: str, done: asyncio.Event) -> str:
        unanswered = (
            "voicemail" if self.config.notifications.record_unanswered else "unanswered"
        )
        deadline = (
            asyncio.get_running_loop().time()
            + self.config.notifications.record_after_seconds
        )
        for attempt in range(2):
            remaining = int(deadline - asyncio.get_running_loop().time())
            if remaining <= 0:
                return unanswered
            log.info("Telegram call connection attempt %d", attempt + 1)
            play_task = asyncio.create_task(
                self.calls.play(
                    target,
                    MediaStream(ExternalMedia.AUDIO, AUDIO),
                    config=CallConfig(timeout=remaining),
                ),
                name=f"telegram-ring-{call_id}",
            )
            ended_task = asyncio.create_task(done.wait(), name=f"source-call-end-{call_id}")
            completed, _ = await asyncio.wait(
                {play_task, ended_task},
                return_when=asyncio.FIRST_COMPLETED,
            )
            if ended_task in completed and play_task not in completed:
                play_task.cancel()
                await asyncio.gather(play_task, return_exceptions=True)
                return "source_ended"
            ended_task.cancel()
            await asyncio.gather(ended_task, return_exceptions=True)
            try:
                await play_task
                await self.calls.record(target, RecordStream(True, AUDIO))
                log.info("Telegram call connected")
                return "connected"
            except (TimedOutAnswer, CallBusy, CallDeclined, CallDiscarded):
                return unanswered
            except TelegramServerError:
                log.warning("Telegram media connection failed on attempt %d", attempt + 1)
                with contextlib.suppress(Exception):
                    await self.calls.leave_call(target)
                if attempt == 0 and not done.is_set():
                    await asyncio.sleep(1)
                    continue
                return unanswered
        return unanswered

    async def _wait_for_voicemail(self, done: asyncio.Event) -> str:
        ended = asyncio.create_task(done.wait(), name="source-call-end-before-recording")
        delay = asyncio.create_task(
            asyncio.sleep(self.config.notifications.record_after_seconds),
            name="unanswered-recording-delay",
        )
        completed, _ = await asyncio.wait(
            {ended, delay}, return_when=asyncio.FIRST_COMPLETED
        )
        for task in (ended, delay):
            if task not in completed:
                task.cancel()
        await asyncio.gather(ended, delay, return_exceptions=True)
        return "source_ended" if ended in completed else "voicemail"

    def _start_playback(self, target: int, call_id: str) -> None:
        self._pstn_connected = False
        self._microphone_frames = 0
        self._reset_audio_diagnostics()
        self._playback_buffer.clear()
        self._playback_buffer.extend(_establishment_beep())
        self._playback_task = asyncio.create_task(
            self._playback_loop(target, call_id),
            name=f"telegram-playback-{call_id}",
        )

    async def _stop_playback(self) -> None:
        if self._playback_task is not None:
            self._playback_task.cancel()
            await asyncio.gather(self._playback_task, return_exceptions=True)
            self._playback_task = None
        self._playback_buffer.clear()
        self._pstn_connected = False

    def _reset_audio_diagnostics(self) -> None:
        self._audio_meters: dict[str, _AudioMeter] = {}
        self._audio_drops: dict[str, int] = {}
        self._playback_dropped_bytes = 0
        self._last_provider_audio_at = 0.0
        self._last_microphone_audio_at = 0.0

    def _audio_meter(self, name: str) -> _AudioMeter:
        if not hasattr(self, "_audio_meters"):
            self._reset_audio_diagnostics()
        return self._audio_meters.setdefault(name, _AudioMeter())

    async def _playback_loop(self, target: int, call_id: str) -> None:
        loop = asyncio.get_running_loop()
        next_frame_at = loop.time()
        silence = bytes(TELEGRAM_FRAME_BYTES)
        sent_frames = 0
        underruns = 0
        meter = self._audio_meter("playback")
        started_at = loop.time()
        log.info("Telegram playback started: rate=48000 channels=1 frame_bytes=%d", TELEGRAM_FRAME_BYTES)
        while self._telegram_connected:
            if len(self._playback_buffer) >= TELEGRAM_FRAME_BYTES:
                frame = bytes(self._playback_buffer[:TELEGRAM_FRAME_BYTES])
                del self._playback_buffer[:TELEGRAM_FRAME_BYTES]
            else:
                frame = silence
                underruns += 1
            try:
                send_started = loop.time()
                await self.calls.send_frame(target, Device.MICROPHONE, frame)
                sent_frames += 1
                meter.add(frame)
                if sent_frames == 1 or sent_frames % 500 == 0:
                    log.info(
                        "Telegram playback account=%s frames=%d signal=%d peak=%d rms=%d underruns=%d elapsed=%.3fs send_ms=%.2f buffered_ms=%.1f dropped_bytes=%d pstn_connected=%s provider_age=%s microphone_age=%s drops=%s",
                        self._call_accounts.get(self._active_call_id or call_id),
                        sent_frames, meter.signal_frames, meter.peak, meter.rms, underruns, loop.time() - started_at,
                        (loop.time() - send_started) * 1000, len(self._playback_buffer) / 96,
                        self._playback_dropped_bytes, self._pstn_connected,
                        _audio_age(self._last_provider_audio_at), _audio_age(self._last_microphone_audio_at), self._audio_drops,
                    )
            except NotInCallError:
                done = self._call_done.get(self._active_call_id or call_id)
                if done is not None:
                    done.set()
                return
            except Exception as error:
                log.warning("Telegram playback stopped: %s", type(error).__name__)
                done = self._call_done.get(self._active_call_id or call_id)
                if done is not None:
                    done.set()
                return
            next_frame_at += TELEGRAM_FRAME_SECONDS
            now = loop.time()
            if next_frame_at < now:
                next_frame_at = now
            await asyncio.sleep(next_frame_at - now)

    async def _on_remote_audio(self, _: PyTgCalls, update: StreamFrames) -> None:
        call_id = self._active_call_id
        if call_id is None or self._call_modes.get(call_id) != "bridge":
            return
        account_index = self._call_accounts.get(call_id)
        if account_index is None:
            return
        count = getattr(self, "_microphone_frames", 0)
        meter = self._audio_meter("microphone")
        for frame in update.frames:
            count += 1
            meter.add(frame.frame)
            self._last_microphone_audio_at = time.monotonic()
            if count == 1 or count % 500 == 0:
                log.info("Telegram microphone account=%d frames=%d frame_bytes=%d signal=%d peak=%d rms=%d", account_index, count, len(frame.frame), meter.signal_frames, meter.peak, meter.rms)
            pcm = _downsample_48k_to_8k(frame.frame)
            if pcm:
                await self._send_monitor_command(call_id, account_index, "call_audio", audio=pcm)
        self._microphone_frames = count

    async def _on_telegram_hangup(self, _: PyTgCalls, update: ChatUpdate) -> None:
        call_id = self._active_call_id
        if call_id is None or not self._telegram_connected:
            return
        log.info("Telegram call ended (status=%s)", update.status)
        account_index = self._call_accounts.get(call_id)
        if account_index is not None:
            request_id = ""
            for candidate, context in self._outgoing_pending.items():
                if str(context.get("call_id")) == call_id:
                    request_id = candidate
                    break
            await self._send_monitor_command(
                call_id,
                account_index,
                "hangup_call",
                request_id=request_id,
            )
        done = self._call_done.get(call_id)
        if done is not None:
            done.set()

    async def _send_monitor_command(
        self,
        call_id: str,
        account_index: int,
        command: str,
        *,
        mode: str = "",
        audio: bytes = b"",
        request_id: str = "",
        number: str = "",
    ) -> None:
        if self._monitor_input is None:
            raise RuntimeError("monitor command channel is unavailable")
        payload: dict[str, Any] = {
            "type": command,
            "account_index": account_index,
            "call_id": call_id.removeprefix(f"{account_index}:"),
        }
        if mode:
            payload["mode"] = mode
        if audio:
            payload["audio"] = base64.b64encode(audio).decode("ascii")
        if request_id:
            payload["request_id"] = request_id
        if number:
            payload["number"] = number
        async with self._monitor_lock:
            self._monitor_input.write(json.dumps(payload, separators=(",", ":")).encode() + b"\n")
            await self._monitor_input.drain()

    async def _send_recording(self, call_id: str, account: str, peer: str) -> None:
        pcm = bytes(self._recordings.get(call_id, b""))
        if not pcm:
            await self.bot.send_message(
                "<b>Call recording unavailable</b>\nNo source audio was received for this call."
            )
            return
        recording = io.BytesIO()
        recording.name = "voicemail.wav"
        with wave.open(recording, "wb") as output:
            output.setnchannels(1)
            output.setsampwidth(2)
            output.setframerate(8000)
            output.writeframes(pcm)
        recording.seek(0)
        caption = (
            f"<b>Call recording</b>\nAccount: <code>{account}</code>\n"
            f"From: <code>{html.escape(peer)}</code>"
        )
        for attempt in range(3):
            try:
                await self.bot.send_recording(recording.getvalue(), caption)
                return
            except RuntimeError:
                if attempt == 2:
                    raise
                await asyncio.sleep(2 ** attempt)


def _audio_age(at: float) -> str:
    return f"{time.monotonic() - at:.3f}s" if at else "never"


def _upsample_8k_to_48k(pcm: bytes) -> bytes:
    if len(pcm) % 2:
        return b""
    output = bytearray(len(pcm) * 6)
    target = 0
    for offset in range(0, len(pcm), 2):
        sample = pcm[offset : offset + 2]
        for _ in range(6):
            output[target : target + 2] = sample
            target += 2
    return bytes(output)


def _downsample_48k_to_8k(pcm: bytes) -> bytes:
    frame_bytes = 12
    usable = len(pcm) - len(pcm) % frame_bytes
    return b"".join(pcm[offset : offset + 2] for offset in range(0, usable, frame_bytes))


def _establishment_beep() -> bytes:
    samples = int(48_000 * 0.2)
    return b"".join(
        struct.pack("<h", int(8_000 * math.sin(2 * math.pi * 880 * sample / 48_000)))
        for sample in range(samples)
    )


def _is_e164(number: str) -> bool:
    return (
        7 <= len(number) <= 16
        and number.startswith("+")
        and number[1] != "0"
        and number[1:].isdigit()
    )

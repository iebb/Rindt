from __future__ import annotations

import asyncio
import contextlib
import logging
from collections.abc import Awaitable, Callable
from typing import Any

import aiohttp


log = logging.getLogger(__name__)
BotResponse = str | dict[str, Any]
CommandHandler = Callable[[str, int], Awaitable[BotResponse | None]]


class TelegramBot:
    def __init__(self, token: str, allowed_user_ids: tuple[int, ...]) -> None:
        self._base_url = f"https://api.telegram.org/bot{token}"
        self._allowed_user_ids = frozenset(allowed_user_ids)
        self._session: aiohttp.ClientSession | None = None
        self._poll_task: asyncio.Task[None] | None = None
        self._command_handler: CommandHandler | None = None

    async def start(self, command_handler: CommandHandler) -> None:
        self._session = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=40))
        self._command_handler = command_handler
        await self._request("deleteWebhook", {})
        await self._request(
            "setMyCommands",
            {
                "commands": [
                    {"command": "status", "description": "Check JustCall account status"},
                    {"command": "dial", "description": "Dial an E.164 number"},
                    {"command": "messages", "description": "Get recent SMS for one account"},
                    {"command": "help", "description": "Show command usage"},
                ]
            },
        )
        self._poll_task = asyncio.create_task(self._poll(), name="telegram-bot-poll")

    async def close(self) -> None:
        if self._poll_task is not None:
            self._poll_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await self._poll_task
        if self._session is not None:
            await self._session.close()

    async def send_message(self, text: str, chat_id: int | None = None) -> None:
        targets = (chat_id,) if chat_id is not None else tuple(sorted(self._allowed_user_ids))
        delivered = 0
        for target in targets:
            try:
                await self._request(
                    "sendMessage",
                    {
                        "chat_id": target,
                        "text": text,
                        "parse_mode": "HTML",
                        "disable_web_page_preview": True,
                    },
                )
                delivered += 1
            except RuntimeError:
                log.warning("Telegram bot message delivery failed for an allowed user")
        if delivered == 0:
            raise RuntimeError("Telegram bot message delivery failed")

    async def send_recording(self, data: bytes, caption: str) -> None:
        delivered = 0
        for target in sorted(self._allowed_user_ids):
            form = aiohttp.FormData()
            form.add_field("chat_id", str(target))
            form.add_field("caption", caption)
            form.add_field("parse_mode", "HTML")
            form.add_field(
                "document",
                data,
                filename="call-recording.wav",
                content_type="audio/wav",
            )
            try:
                await self._request("sendDocument", form)
                delivered += 1
            except RuntimeError:
                log.warning("Telegram bot recording delivery failed for an allowed user")
        if delivered == 0:
            raise RuntimeError("Telegram bot recording delivery failed")

    async def _poll(self) -> None:
        offset = 0
        while True:
            try:
                response = await self._request(
                    "getUpdates",
                    {
                        "offset": offset,
                        "timeout": 30,
                        "allowed_updates": ["message", "callback_query"],
                    },
                )
                for update in response.get("result", []):
                    offset = max(offset, int(update.get("update_id", 0)) + 1)
                    await self._handle_update(update)
            except asyncio.CancelledError:
                raise
            except Exception as error:
                log.warning("Telegram bot polling failed: %s", type(error).__name__)
                await asyncio.sleep(2)

    async def _handle_update(self, update: dict[str, Any]) -> None:
        if update.get("callback_query"):
            await self._handle_callback(update["callback_query"])
            return
        message = update.get("message") or {}
        chat = message.get("chat") or {}
        sender = message.get("from") or {}
        chat_id = int(chat.get("id", 0))
        sender_id = int(sender.get("id", 0))
        if chat.get("type") != "private" or chat_id != sender_id or sender_id not in self._allowed_user_ids:
            return
        text = str(message.get("text") or "").strip()
        if not text or self._command_handler is None:
            return
        response = await self._command_handler(text, sender_id)
        if response:
            await self._send_response(response, chat_id)

    async def _handle_callback(self, callback: dict[str, Any]) -> None:
        sender_id = int((callback.get("from") or {}).get("id", 0))
        message = callback.get("message") or {}
        chat = message.get("chat") or {}
        chat_id = int(chat.get("id", 0))
        callback_id = str(callback.get("id") or "")
        if (
            chat.get("type") != "private"
            or chat_id != sender_id
            or sender_id not in self._allowed_user_ids
            or self._command_handler is None
        ):
            return
        await self._request("answerCallbackQuery", {"callback_query_id": callback_id})
        data = str(callback.get("data") or "")
        response = await self._command_handler("callback:" + data, sender_id)
        if not response:
            return
        message_id = int(message.get("message_id", 0))
        payload = self._response_payload(response, chat_id)
        if message_id:
            payload["message_id"] = message_id
            try:
                await self._request("editMessageText", payload)
                return
            except RuntimeError:
                pass
        await self._send_response(response, chat_id)

    async def _send_response(self, response: BotResponse, chat_id: int) -> None:
        payload = self._response_payload(response, chat_id)
        await self._request("sendMessage", payload)

    def _response_payload(self, response: BotResponse, chat_id: int) -> dict[str, Any]:
        if isinstance(response, str):
            text = response
            buttons = []
        else:
            text = str(response.get("text") or "")
            buttons = response.get("buttons") or []
        payload: dict[str, Any] = {
            "chat_id": chat_id,
            "text": text,
            "parse_mode": "HTML",
            "disable_web_page_preview": True,
        }
        if buttons:
            payload["reply_markup"] = {
                "inline_keyboard": [
                    [{"text": str(label), "callback_data": str(data)} for label, data in row]
                    for row in buttons
                ]
            }
        return payload

    async def _request(self, method: str, data: Any) -> dict[str, Any]:
        if self._session is None:
            raise RuntimeError("Telegram bot is not started")
        try:
            request_args = {"data": data} if isinstance(data, aiohttp.FormData) else {"json": data}
            async with self._session.post(f"{self._base_url}/{method}", **request_args) as response:
                payload = await response.json()
        except Exception:
            raise RuntimeError("Telegram Bot API request failed") from None
        if response.status != 200 or not payload.get("ok"):
            raise RuntimeError("Telegram Bot API rejected the request")
        return payload

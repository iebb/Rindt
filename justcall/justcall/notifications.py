from __future__ import annotations

import asyncio
import contextlib
import logging

import aiohttp

from .config import BarkConfig, NotificationRules


log = logging.getLogger(__name__)


class NotificationManager:
    """Deliver optional notifications without blocking the call bridge."""

    def __init__(self, bark: BarkConfig, rules: NotificationRules) -> None:
        self.bark = bark
        self.rules = rules
        self.queue: asyncio.Queue[dict] = asyncio.Queue(maxsize=256)
        self.session: aiohttp.ClientSession | None = None
        self.worker: asyncio.Task[None] | None = None

    async def start(self) -> None:
        if not self.rules.message_bark and not self.rules.call_bark:
            return
        self.session = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=10))
        self.worker = asyncio.create_task(self._run(), name="notification-delivery")

    def enqueue(self, event: dict) -> None:
        if not _supports_event(self.rules, event):
            return
        try:
            self.queue.put_nowait(dict(event))
        except asyncio.QueueFull:
            log.warning("notification queue is full; dropping %s event", event.get("type"))

    async def close(self) -> None:
        if self.worker is not None:
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.queue.join(), timeout=3)
            self.worker.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await self.worker
            self.worker = None
        if self.session is not None:
            await self.session.close()
            self.session = None

    async def _run(self) -> None:
        assert self.session is not None
        while True:
            event = await self.queue.get()
            try:
                title, body, continuous = _event_content(event)
                await send_bark(
                    self.bark,
                    title,
                    body,
                    continuous=continuous,
                    session=self.session,
                )
            except Exception as error:
                log.warning("Bark notification failed: %s", error)
            finally:
                self.queue.task_done()


async def send_bark(
    config: BarkConfig,
    title: str,
    body: str,
    *,
    continuous: bool = False,
    session: aiohttp.ClientSession | None = None,
) -> None:
    payload: dict[str, object] = {
        "device_key": config.device_key,
        "title": title[:200],
        "body": body[:4000],
        "level": config.level,
    }
    if config.group:
        payload["group"] = config.group
    if config.sound:
        payload["sound"] = config.sound
    if continuous and config.continuous_call:
        payload["call"] = "1"

    own_session = session is None
    if session is None:
        session = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=10))
    try:
        try:
            async with session.post(
                f"{config.server_url.rstrip('/')}/push", json=payload
            ) as response:
                if not 200 <= response.status < 300:
                    raise RuntimeError(f"Bark HTTP {response.status}")
                with contextlib.suppress(aiohttp.ContentTypeError, ValueError):
                    result = await response.json(content_type=None)
                    if isinstance(result, dict) and int(result.get("code", 200)) != 200:
                        raise RuntimeError("Bark rejected the notification")
        except (aiohttp.ClientError, asyncio.TimeoutError) as error:
            raise RuntimeError("Bark connection failed") from error
    finally:
        if own_session:
            await session.close()


def _supports_event(rules: NotificationRules, event: dict) -> bool:
    event_type = event.get("type")
    return (event_type == "sms" and rules.message_bark) or (
        event_type == "call"
        and rules.call_bark
        and event.get("direction") != "outgoing"
        and event.get("state", "ringing") == "ringing"
    )


def _event_content(event: dict) -> tuple[str, str, bool]:
    account = str(event.get("account") or f"#{int(event.get('account_index', -1)) + 1}")
    if event.get("type") == "sms":
        sender = str(event.get("sender") or "未知号码")
        return f"短信 · {account}", f"{sender}\n{event.get('text') or ''}", False
    peer = str(event.get("peer") or "未知号码")
    return f"来电 · {account}", peer, True

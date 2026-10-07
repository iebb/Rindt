from __future__ import annotations

import asyncio
import base64
import contextlib
import hmac
import json
import logging
import os
import pathlib
import re
import sqlite3
import tempfile
import time
import uuid
from collections.abc import Callable
from typing import Any

from aiohttp import WSMsgType, web

from .apns import APNsError, APNsProvider
from .accounts import (
    MAX_ACCOUNT_IMPORT_BYTES,
    account_key,
    credential_revision,
    load_configured_account_document,
    load_account_document_from_value,
    merge_account_document,
    save_account_document,
    validate_mobile_import,
)
from .config import Config
from .account_sessions import AccountSessions, SessionError
from .account_routes import effective_incoming_route
from .runtime_status import initial_account_state, merge_account_event, mobile_account_event, public_account_state

log = logging.getLogger(__name__)
TERMINAL_STATES = {"ended", "dial_rejected", "prepare_dial", "prepare_answer", "media_connect", "media_closed"}
PUSH_ACK_TIMEOUT = 1.0


def _account_number(account: dict[str, Any]) -> str:
    explicit = str(account.get("e164") or account.get("user_id") or "").strip()
    if explicit:
        return "+" + explicit.lstrip("+")
    return "+" + str(account.get("country_code", "")).strip().lstrip("+") + str(account.get("mobile", "")).strip()


def _atomic_json(path: pathlib.Path, value: object) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    name = ""
    try:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as target:
            name = target.name
            os.chmod(name, 0o600)
            json.dump(value, target, ensure_ascii=False)
            target.flush()
            os.fsync(target.fileno())
        os.replace(name, path)
    finally:
        if name:
            pathlib.Path(name).unlink(missing_ok=True)


class MobileBackend:
    def __init__(self, config: Config, on_accounts_saved: Callable[[], None] | None = None) -> None:
        self.config = config
        self.on_accounts_saved = on_accounts_saved
        self.reloading = False
        self.other_calls_active: Callable[[], bool] = lambda: False
        self.provider = APNsProvider(config.apns)
        self.devices: dict[str, dict[str, Any]] = {}
        try:
            self.devices = json.loads(config.mobile.devices.read_text(encoding="utf-8"))
        except FileNotFoundError:
            pass
        except (ValueError, OSError):
            log.warning("Could not load iOS device registrations")
        if not isinstance(self.devices, dict):
            self.devices = {}
        self.accounts: dict[str, dict[str, Any]] = {}
        self.account_definitions: dict[str, dict] = {}
        try:
            _, accounts = load_configured_account_document(config.accounts)
            # Mirror the monitor's loader, which skips entries without mobile.
            for index, account in enumerate(account for account in accounts if isinstance(account, dict) and str(account.get("mobile") or "").strip()):
                number = _account_number(account)
                self.accounts[number] = initial_account_state(account, index)
                self.account_definitions[number] = account
        except (OSError, ValueError, TypeError, AttributeError):
            pass  # The web UI remains available while an installation is configured.
        self.calls: dict[tuple[int, str], dict[str, Any]] = {}
        self.owners: dict[tuple[int, str], str] = {}
        self.outgoing: dict[tuple[int, str], str] = {}
        self.mobile_calls: set[tuple[int, str]] = set()
        self.media_routes: dict[tuple[int, str], dict[str, Any]] = {}
        self.skipped_devices: dict[tuple[int, str], set[str]] = {}
        self.recording_fallbacks: set[tuple[int, str]] = set()
        self.on_unanswered = None
        self.connections: dict[str, tuple[web.WebSocketResponse, asyncio.Queue]] = {}
        self.disconnects: dict[str, asyncio.Task] = {}
        self.push_tasks: set[asyncio.Task] = set()
        self.voip_push_tasks: set[asyncio.Task] = set()
        self.session_watchdog: asyncio.Task | None = None
        self.pending_pushes: dict[tuple[str, str], asyncio.Task] = {}
        self.writer: asyncio.StreamWriter | None = None
        self.writer_lock = asyncio.Lock()
        self.account_sessions = AccountSessions(
            config.session.parent / "account-ownership.json", _atomic_json,
            self._write, self.accounts, self._account_busy,
            lambda account: credential_revision(self.account_definitions.get(account, {})),
        )

    def add_routes(self, app: web.Application) -> None:
        if self.config.mobile.enabled:
            app.middlewares.append(self._api_errors)
            app.add_routes([
                web.get("/api/mobile/bootstrap", self.bootstrap),
                web.post("/api/mobile/accounts/import", self.import_accounts),
                web.post("/api/mobile/session/acquire", self.acquire_session),
                web.post("/api/mobile/session/release", self.release_session),
                web.post("/api/mobile/session/activity", self.session_activity),
                web.post("/api/mobile/session/invalidate", self.invalidate_session),
                web.post("/api/mobile/register", self.register),
                web.delete("/api/mobile/register", self.unregister),
                web.get("/api/mobile/accounts", self.account_list),
                web.post("/api/mobile/preferences", self.preferences),
                web.get("/api/mobile/messages", self.messages),
                web.get("/api/mobile/ws", self.websocket),
            ])

    @web.middleware
    async def _api_errors(self, request: web.Request, handler):
        try:
            return await handler(request)
        except SessionError as error:
            return web.json_response({"error": str(error), "code": error.code}, status=error.status, headers={"Cache-Control": "no-store"})
        except web.HTTPException as error:
            if request.path.startswith("/api/mobile/"):
                code = {401: "invalid_token", 409: "call_in_progress", 503: "reloading"}.get(error.status, "invalid_request")
                if error.status == 400 and request.path == "/api/mobile/accounts/import":
                    code = "invalid_accounts"
                return web.json_response({"error": error.text, "code": code}, status=error.status, headers={"Cache-Control": "no-store"})
            raise

    async def start(self) -> None:
        self.provider.start()
        if self.session_watchdog is None:
            self.session_watchdog = asyncio.create_task(self._watch_account_sessions())

    async def _watch_account_sessions(self) -> None:
        while True:
            await asyncio.sleep(5)
            if not self.reloading and self.writer is not None:
                await self.account_sessions.ensure_blocked_paused()
                await self.account_sessions.reclaim_expired()

    def attach_monitor(self, writer: asyncio.StreamWriter) -> None:
        self.account_sessions.monitor_changed()
        self.writer = writer

    def _account_busy(self, account: str) -> bool:
        index = self.accounts[account]["account_index"]
        return any(key[0] == index for key in self.calls) or any(key[0] == index for key in self.outgoing)

    async def _session_request(self, request: web.Request, *, optional_session: bool = False) -> tuple[str, str, str]:
        self._authorize(request)
        self._require_available()
        try:
            value = await request.json()
            device_id, account, session_id = (str(value.get(field) or "") for field in ("device_id", "account", "session_id"))
            if session_id or not optional_session:
                uuid.UUID(session_id)
        except (ValueError, TypeError, AttributeError) as error:
            raise web.HTTPBadRequest(text="A device, account and UUID session_id are required") from error
        device = self.devices.get(device_id)
        if device is None or account not in device.get("accounts", []) or account not in self.accounts:
            raise web.HTTPForbidden(text="Register this device for the account first")
        return device_id, account, session_id

    async def acquire_session(self, request: web.Request) -> web.Response:
        device_id, account, session_id = await self._session_request(request)
        value = await request.json()
        leased = value.get("lease_seconds") == 180
        await self.account_sessions.acquire(account, device_id, session_id, leased=leased, user_initiated=value.get("user_initiated") is True)
        owner = self.account_sessions.owners.get(account, {})
        return web.json_response({"ok": True, "state": "local", "account": account, "session_id": session_id, "lease_seconds": owner.get("lease_seconds", 0)}, headers={"Cache-Control": "no-store"})

    async def session_activity(self, request: web.Request) -> web.Response:
        device_id, account, session_id = await self._session_request(request)
        value = await request.json()
        if type(value.get("active")) is not bool:
            raise web.HTTPBadRequest(text="An active call state is required")
        ready_id = value.get("ready_id", "")
        if ready_id:
            try:
                uuid.UUID(ready_id)
            except (ValueError, TypeError, AttributeError) as error:
                raise web.HTTPBadRequest(text="A UUID ready_id is required") from error
        self.account_sessions.report_activity(account, device_id, session_id, active=value["active"], ready_id=ready_id)
        return web.json_response({"ok": True, "state": "local"}, headers={"Cache-Control": "no-store"})

    async def release_session(self, request: web.Request) -> web.Response:
        device_id, account, session_id = await self._session_request(request)
        value = await request.json()
        await self.account_sessions.release(account, device_id, session_id, explicit_restore=value.get("explicit_restore") is True)
        return web.json_response({"ok": True, "state": "server", "connection_state": "connecting", "account": account, "session_id": session_id}, headers={"Cache-Control": "no-store"})

    async def invalidate_session(self, request: web.Request) -> web.Response:
        device_id, account, session_id = await self._session_request(request, optional_session=True)
        value = await request.json()
        revision = value.get("credential_revision")
        if not isinstance(revision, str) or not re.fullmatch(r"[0-9a-f]{64}", revision):
            raise web.HTTPBadRequest(text="A credential_revision is required")
        await self.account_sessions.invalidate(account, device_id, session_id, reason=value.get("reason"), revision=revision)
        status = self.account_sessions.status(account) or {}
        if status:
            self.accounts[account].update(status)
            for target, device in self.devices.items():
                if account in device.get("accounts", []):
                    self._enqueue(target, {"type": "status", **public_account_state(self.accounts[account])})
        return web.json_response({"ok": True, "state": "paused", "account": account, "error_code": status.get("error_code", "")}, headers={"Cache-Control": "no-store"})

    def _authorize(self, request: web.Request) -> None:
        supplied = request.headers.get("Authorization", "")
        expected = "Bearer " + self.config.mobile.api_token
        if not self.config.mobile.enabled or not self.config.mobile.api_token or not hmac.compare_digest(supplied.encode(), expected.encode()):
            raise web.HTTPUnauthorized(text="A valid mobile pairing token is required")

    def _device(self, request: web.Request) -> tuple[str, dict[str, Any]]:
        self._authorize(request)
        device_id = request.query.get("device_id", "")
        device = self.devices.get(device_id)
        if not device:
            raise web.HTTPForbidden(text="Register this device first")
        return device_id, device

    def _account_for_device(self, value: dict[str, Any], device_id: str) -> dict[str, Any]:
        result = dict(value)
        # Recovery identifiers are private to the device that owns the session.
        # Always derive them at delivery time, never retain them in shared state.
        result.pop("restore_session_id", None)
        result.update(self.account_sessions.reception_status(str(value.get("account") or ""), device_id))
        definition = self.account_definitions.get(str(value.get("account") or ""), {})
        result["credential_revision"] = credential_revision(definition)
        result.update(incoming_route=definition.get("incoming_route", "default"), effective_incoming_route=effective_incoming_route(self.config, definition))
        return result

    def incoming_route(self, account: str) -> str:
        return effective_incoming_route(self.config, self.account_definitions.get(account, {}))

    @staticmethod
    def _incoming_accounts(device: dict) -> list[str]:
        return [number for number in device.get("incoming_accounts", device.get("accounts", [])) if number in device.get("accounts", [])]

    def _snapshot(self, device_id: str) -> dict:
        device = self.devices[device_id]
        return {
            "type": "snapshot", "accounts": self._visible_accounts(device, device_id),
            "incoming_accounts": self._incoming_accounts(device),
            "calls": [self._for_device(event, device_id) for key, event in self.calls.items()
                      if key in self.mobile_calls and event.get("account") in device["accounts"]
                      and (event.get("direction") == "outgoing" or event.get("account") in self._incoming_accounts(device))
                      and device_id not in self.skipped_devices.get(key, set())],
        }

    def set_incoming_accounts(self, device_id: str, incoming: object) -> None:
        device = self.devices.get(device_id)
        if device is None:
            raise ValueError("设备尚未注册")
        if not isinstance(incoming, list) or any(not isinstance(number, str) or number not in device["accounts"] for number in incoming):
            raise ValueError("接听号码必须是本设备已关联的号码")
        editable = {number for number in device["accounts"] if number in self.accounts and self.incoming_route(number) == "ios"}
        # Non-iOS destinations have no phone switch. Keep their stored choice
        # so changing the account back to iOS restores that existing preference.
        incoming = list(dict.fromkeys([number for number in self._incoming_accounts(device) if number not in editable]
                                     + [number for number in incoming if number in editable]))
        if set(incoming) == set(self._incoming_accounts(device)):
            return
        if device_id in self.owners.values() or device_id in self.outgoing.values() or any(owner.get("device_id") == device_id for owner in self.account_sessions.owners.values()):
            raise ValueError("请先结束通话并恢复服务器接听，再修改接听号码")
        previous = dict(device)
        device["incoming_accounts"] = incoming
        try:
            self._save_devices()
        except OSError:
            self.devices[device_id] = previous
            raise
        for key, event in self.calls.items():
            if event.get("direction") != "outgoing" and event.get("account") not in incoming:
                self._enqueue(device_id, {**event, "state": "ended", "reason": "incoming_disabled"})
        self._enqueue(device_id, self._snapshot(device_id))

    async def preferences(self, request: web.Request) -> web.Response:
        self._authorize(request)
        self._require_available()
        try:
            value = await request.json()
            device_id = str(value.get("device_id") or "")
            if device_id not in self.devices:
                raise web.HTTPForbidden(text="Register this device first")
            self.set_incoming_accounts(device_id, value.get("incoming_accounts"))
        except (ValueError, TypeError, AttributeError) as error:
            raise web.HTTPBadRequest(text=str(error)) from error
        return web.json_response({"ok": True, **self._snapshot(device_id)})

    def _visible_accounts(self, device: dict[str, Any], device_id: str) -> list[dict[str, Any]]:
        return [self._account_for_device(public_account_state({**value, **(self.account_sessions.status(key) or {})}), device_id) for key, value in self.accounts.items() if key in device["accounts"]]

    def _require_available(self) -> None:
        if self.reloading:
            raise web.HTTPServiceUnavailable(text="账户正在更新，请稍后重试")

    async def bootstrap(self, request: web.Request) -> web.Response:
        self._authorize(request)
        self._require_available()
        try:
            _, accounts = load_configured_account_document(self.config.accounts)
        except ValueError as error:
            raise web.HTTPBadRequest(text=str(error)) from error
        # Bootstrap does not register a device or alter its existing subscriptions.
        return web.json_response({"accounts": accounts}, headers={"Cache-Control": "no-store"})

    async def import_accounts(self, request: web.Request) -> web.Response:
        self._authorize(request)
        self._require_available()
        if self.on_accounts_saved is None:
            raise web.HTTPServiceUnavailable(text="服务器暂时无法更新账户")
        try:
            raw = await request.read()
            if len(raw) > MAX_ACCOUNT_IMPORT_BYTES:
                raise ValueError("账户文件不能超过 512 KB")
            _, incoming = load_account_document_from_value(json.loads(raw))
            validate_mobile_import(incoming)
            document, _ = load_configured_account_document(self.config.accounts)
            document = merge_account_document(document, incoming, preserve_display_metadata=True)
        except (UnicodeDecodeError, ValueError, TypeError) as error:
            raise web.HTTPBadRequest(text=str(error)) from error
        # No await between checking calls and committing. The gate remains closed
        # until this instance stops, including while the response is being sent.
        self._require_available()
        if self.calls or self.outgoing or self.other_calls_active():
            raise web.HTTPConflict(text="请在通话结束后重试")
        if any(owner.get("device_id") for owner in self.account_sessions.owners.values()):
            raise SessionError(409, "session_owned", "请先结束本地接管，再同步账户")
        self.reloading = True
        try:
            save_account_document(self.config.accounts, document)
            self.account_sessions.credentials_updated({account_key(account): credential_revision(account) for account in incoming})
        except OSError as error:
            self.reloading = False
            raise web.HTTPInternalServerError(text="无法保存账户，请重试") from error
        response = web.json_response({"accounts": document["accounts"]}, headers={"Cache-Control": "no-store"})
        try:
            await response.prepare(request)
            await response.write_eof()
        finally:
            # Flush the successful result before closing the web server. Even a
            # disconnect must reload credentials that have already been saved.
            self.on_accounts_saved()
        return response

    async def register(self, request: web.Request) -> web.Response:
        self._authorize(request)
        self._require_available()
        try:
            value = await request.json()
            device_id = str(value.get("device_id") or "")
            if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", device_id):
                raise ValueError("device_id is invalid")
            environment = value.get("environment", "")
            if environment not in {"sandbox", "production"}:
                raise ValueError("environment must be sandbox or production")
            accounts = value.get("accounts", [])
            previous = self.devices.get(device_id)
            # A web deletion must not prevent an existing phone from reconnecting.
            # Retain its requested subscriptions until it syncs; snapshots only
            # expose accounts that still exist, including an empty list.
            known_accounts = set(self.accounts)
            if previous:
                known_accounts.update(previous["accounts"])
            if not isinstance(accounts, list) or any(not isinstance(account, str) or account not in known_accounts for account in accounts):
                raise ValueError("accounts must name imported Jochen accounts in E.164 format")
            incoming = value.get("incoming_accounts")
            if incoming is None:
                incoming = ([number for number in previous["incoming_accounts"] if number in accounts]
                            + [number for number in accounts if number not in previous["accounts"]]) if previous and "incoming_accounts" in previous else list(accounts)
            if not isinstance(incoming, list) or any(not isinstance(number, str) or number not in accounts for number in incoming):
                raise ValueError("incoming_accounts must be a subset of accounts")
            tokens = {}
            for field in ("apns_token", "voip_token"):
                token = str(value.get(field) or "").lower()
                if token and not re.fullmatch(r"[0-9a-f]{32,256}", token):
                    raise ValueError(f"{field} is invalid")
                tokens[field] = token
            self._require_available()
            if previous and (set(previous["accounts"]) != set(accounts) or set(self._incoming_accounts(previous)) != set(incoming)) and (
                device_id in self.owners.values() or device_id in self.outgoing.values()
                or any(owner.get("device_id") == device_id for owner in self.account_sessions.owners.values())
            ):
                raise web.HTTPConflict(text="请在通话结束后修改关联号码")
            self.devices[device_id] = {
                "accounts": list(dict.fromkeys(accounts)), "environment": environment,
                "incoming_accounts": list(dict.fromkeys(incoming)),
                "name": str(value.get("name") or "iPhone")[:80], "last_seen": int(time.time()), **tokens,
            }
            self._save_devices()
        except (ValueError, TypeError, AttributeError) as error:
            raise web.HTTPBadRequest(text=str(error)) from error
        return web.json_response({"ok": True, "accounts": self._visible_accounts(self.devices[device_id], device_id), "incoming_accounts": self._incoming_accounts(self.devices[device_id])})

    async def unregister(self, request: web.Request) -> web.Response:
        self._authorize(request)
        try:
            value = await request.json()
            device_id = str(value.get("device_id") or "")
        except (ValueError, AttributeError) as error:
            raise web.HTTPBadRequest(text="Invalid registration") from error
        if any(owner.get("device_id") == device_id for owner in self.account_sessions.owners.values()):
            raise SessionError(409, "session_owned", "请先结束本地接管，再退出服务器")
        await self._release_device_calls(device_id)
        self.devices.pop(device_id, None)
        self._save_devices()
        connection = self.connections.get(device_id)
        if connection:
            await connection[0].close(code=1000, message=b"unregistered")
        return web.json_response({"ok": True})

    async def account_list(self, request: web.Request) -> web.Response:
        device_id, device = self._device(request)
        return web.json_response({"accounts": self._visible_accounts(device, device_id), "incoming_accounts": self._incoming_accounts(device)})

    async def messages(self, request: web.Request) -> web.Response:
        _, device = self._device(request)
        account = request.query.get("account", "")
        if account not in device["accounts"]:
            raise web.HTTPForbidden(text="Account is not registered for this device")
        try:
            limit = max(1, min(200, int(request.query.get("limit", "100"))))
        except ValueError as error:
            raise web.HTTPBadRequest(text="limit must be a number") from error
        path = self.config.session.parent / "events.sqlite3"
        rows: list[dict] = []
        if path.is_file():
            with sqlite3.connect(f"file:{path}?mode=ro", uri=True) as connection:
                connection.row_factory = sqlite3.Row
                try:
                    columns = {row[1] for row in connection.execute("PRAGMA table_info(messages)")}
                    message_key = ", message_key" if "message_key" in columns else ""
                    rows = [dict(row) for row in connection.execute(
                        "SELECT event_id, account_index, account, sender, text, received_at" + message_key + " FROM messages WHERE account = ? ORDER BY received_at DESC, rowid DESC LIMIT ?",
                        (account, limit),
                    )]
                except sqlite3.OperationalError:
                    pass
        return web.json_response({"messages": rows})

    async def websocket(self, request: web.Request) -> web.WebSocketResponse:
        device_id, device = self._device(request)
        self._require_available()
        # URLSession's compressed client frames can fail RSV validation on
        # current iOS. Keep the small signaling/PCM frames uncompressed.
        ws = web.WebSocketResponse(heartbeat=20, max_msg_size=64 * 1024, compress=False)
        await ws.prepare(request)
        previous = self.connections.get(device_id)
        queue: asyncio.Queue = asyncio.Queue(maxsize=128)
        self.connections[device_id] = (ws, queue)
        if previous:
            await previous[0].close(code=1000, message=b"replaced")
        timeout = self.disconnects.pop(device_id, None)
        if timeout:
            timeout.cancel()
        device["last_seen"] = int(time.time())
        self._save_devices()
        await ws.send_json(self._snapshot(device_id))
        # Reconnects restore the current media decision only to its owner. A
        # relay decision supersedes an offer and must never restart local media.
        for key, event in self.media_routes.items():
            if self.owners.get(key) == device_id and event.get("account") in device["accounts"]:
                self._enqueue(device_id, event)
        sender = asyncio.create_task(self._send_events(ws, queue))
        try:
            async for message in ws:
                if message.type != WSMsgType.TEXT:
                    continue
                command = None
                try:
                    command = json.loads(message.data)
                    if self.connections.get(device_id, (None,))[0] is not ws:
                        break
                    await self.command(device_id, command)
                    if command.get("type") not in {"call_audio", "event_ack"}:
                        await ws.send_json({"type": "command_result", "command": command.get("type"), "request_id": command.get("request_id", ""), "ok": True})
                except (ValueError, TypeError, AttributeError, RuntimeError) as error:
                    await ws.send_json({"type": "error", "request_id": command.get("request_id", "") if isinstance(command, dict) else "", "error": str(error)})
        finally:
            sender.cancel()
            await asyncio.gather(sender, return_exceptions=True)
            if self.connections.get(device_id, (None,))[0] is ws:
                self.connections.pop(device_id, None)
                self.disconnects[device_id] = asyncio.create_task(self._disconnect_timeout(device_id))
        return ws

    async def _send_events(self, ws: web.WebSocketResponse, queue: asyncio.Queue) -> None:
        try:
            while True:
                await ws.send_json(await queue.get())
        except (ConnectionError, RuntimeError):
            await ws.close()

    async def _disconnect_timeout(self, device_id: str) -> None:
        await asyncio.sleep(15)
        await self._release_device_calls(device_id)
        self.disconnects.pop(device_id, None)

    async def _release_device_calls(self, device_id: str) -> None:
        for (index, call_id), owner in list(self.owners.items()):
            if owner == device_id:
                with contextlib.suppress(RuntimeError, ConnectionError):
                    await self._write({"type": "hangup_call", "account_index": index, "call_id": call_id})
        for (index, request_id), owner in list(self.outgoing.items()):
            if owner == device_id:
                with contextlib.suppress(RuntimeError, ConnectionError):
                    await self._write({"type": "hangup_call", "account_index": index, "request_id": request_id})

    async def command(self, device_id: str, value: dict) -> None:
        if value.get("type") == "event_ack":
            if device_id not in self.devices:
                raise ValueError("Device is no longer registered")
            delivery_id = value.get("delivery_id")
            if not isinstance(delivery_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", delivery_id):
                raise ValueError("Invalid delivery acknowledgement")
            pending = self.pending_pushes.pop((device_id, delivery_id), None)
            if pending is not None:
                pending.cancel()
            return
        if self.reloading:
            raise RuntimeError("账户正在更新，请稍后重试")
        device = self.devices.get(device_id)
        if not device:
            raise ValueError("Device is no longer registered")
        account = value.get("account")
        if not isinstance(account, str) or account not in device["accounts"] or account not in self.accounts:
            raise ValueError("Account is not registered for this device")
        index = self.accounts[account]["account_index"]
        kind = value.get("type")
        if account in self.account_sessions.owners and kind in {"dial_call", "answer_call"}:
            raise ValueError("该号码正在本地接管，请先恢复服务器接听")
        if kind not in {"dial_call", "answer_call", "hangup_call", "call_audio", "call_dtmf", "call_media_ready", "call_media_fallback", "device_busy"}:
            raise ValueError("Unsupported mobile command")
        request_id = str(value.get("request_id") or "")[:128]
        command: dict[str, Any] = {"type": kind, "account_index": index, "request_id": request_id}
        if kind in {"dial_call", "answer_call"}:
            media_mode = value.get("media_mode", "relay")
            if media_mode not in {"relay", "direct_mobile"}:
                raise ValueError("Unsupported media mode")
            if media_mode == "direct_mobile":
                command["media_mode"] = media_mode
        if kind == "dial_call":
            number = str(value.get("number") or "")
            if not re.fullmatch(r"\+[1-9][0-9]{5,14}", number) or not request_id:
                raise ValueError("An E.164 phone number and request_id are required")
            if any(key[0] == index for key in self.calls) or any(key[0] == index for key in self.outgoing):
                raise ValueError("This account already has a call")
            command.update(number=number, mode="bridge")
            self.outgoing[(index, request_id)] = device_id
            try:
                await self._write(command)
            except Exception:
                self.outgoing.pop((index, request_id), None)
                raise
            return
        call_id = str(value.get("call_id") or "")
        key = (index, call_id)
        call = self.calls.get(key)
        if call is None:
            if kind == "device_busy":
                return
            # An outgoing call can be cancelled before the provider assigns its ID.
            if kind == "hangup_call" and self.outgoing.get((index, request_id)) == device_id:
                await self._write(command)
                return
            raise ValueError("Call is no longer available")
        command["call_id"] = call_id
        owner = self.owners.get(key)
        if kind == "device_busy":
            if device_id in self.skipped_devices.get(key, set()):
                return
            if call.get("direction") == "outgoing" or key not in self.mobile_calls or account not in self._incoming_accounts(device):
                raise ValueError("This device is not receiving this incoming call")
            if owner is not None:
                return  # A late busy response cannot affect an answered call.
            skipped = self.skipped_devices.setdefault(key, set())
            skipped.add(device_id)
            self._enqueue(device_id, {**call, "state": "ended", "reason": "device_busy"})
            eligible = {identifier for identifier, registration in self.devices.items() if account in self._incoming_accounts(registration)}
            if eligible and eligible <= skipped and self.on_unanswered is not None:
                self.recording_fallbacks.add(key)
                self.mobile_calls.discard(key)
                await self.on_unanswered({**call, "record_only": True})
            return
        if owner is not None and owner != device_id:
            raise ValueError("Call is controlled by another device")
        if kind == "answer_call":
            if self.incoming_route(account) != "ios":
                raise ValueError("Select iOS Rindt as the incoming call destination in Jochen first")
            if account not in self._incoming_accounts(device) or device_id in self.skipped_devices.get(key, set()):
                raise ValueError("This device is not receiving this incoming call")
            if key not in self.mobile_calls or call.get("state") != "ringing" or call.get("direction") == "outgoing":
                raise ValueError("Call is no longer ringing")
            command["mode"] = "bridge"
            # Claim before awaiting a write so simultaneous devices cannot both answer.
            self.owners[key] = device_id
            try:
                await self._write(command)
            except Exception:
                self.owners.pop(key, None)
                raise
            return
        if kind == "hangup_call" and owner is None and key not in self.mobile_calls:
            raise ValueError("Call is controlled by another service")
        if kind == "hangup_call" and owner is None and account not in self._incoming_accounts(device):
            raise ValueError("This device is not receiving this incoming call")
        if kind in {"call_audio", "call_dtmf"} and owner != device_id:
            raise ValueError("Answer this call before sending audio")
        if kind in {"call_media_ready", "call_media_fallback"}:
            if owner != device_id or key not in self.mobile_calls:
                raise ValueError("Call is not controlled by this device")
            route = self.media_routes.get(key)
            revision = value.get("media_revision")
            if type(revision) is not int or revision <= 0 or not route or revision > route.get("media_revision", 0):
                raise ValueError("Media route is no longer current")
            if revision < route["media_revision"]:
                # The provider may replace a route while the phone is still
                # closing its previous attempt. That is not a call failure.
                self._enqueue(device_id, route)
                return
            if route.get("state") == "relay":
                # A delayed ready/fallback after the acknowledged switch must
                # not reopen either transport. Replay the established decision.
                self._enqueue(device_id, route)
                return
            command["media_revision"] = revision
        if kind in {"call_audio", "call_dtmf"} and call.get("media_mode") == "direct_mobile":
            # The phone owns media. Never forward duplicate PCM or DTMF into
            # the monitor while its CallEx signaling remains on the server.
            return
        if kind == "call_audio":
            audio = str(value.get("audio") or "")
            try:
                pcm = base64.b64decode(audio, validate=True)
            except ValueError as error:
                raise ValueError("Invalid PCM frame") from error
            if not pcm or len(pcm) > 8000 or len(pcm) % 2:
                raise ValueError("PCM must be 8 kHz mono signed 16-bit little-endian, at most 500 ms")
            command["audio"] = audio
        if kind == "call_dtmf":
            digit = str(value.get("digit") or "").upper()
            if len(digit) != 1 or digit not in "0123456789*#ABCD":
                raise ValueError("Invalid DTMF digit")
            command["digit"] = digit
        await self._write(command)
        if kind in {"call_media_ready", "call_media_fallback"}:
            # The write can yield while a new revision or hangup arrives.
            # Only update the offer this command actually acknowledged.
            current_route = self.media_routes.get(key)
            if current_route is route and current_route.get("state") == "offer":
                if kind == "call_media_fallback":
                    current_route["ready"] = False
                    current_route["fallback_pending"] = True
                elif not current_route.get("fallback_pending"):
                    current_route["ready"] = True

    async def _write(self, command: dict) -> None:
        if self.writer is None or self.writer.is_closing():
            raise RuntimeError("The Jochen call bridge is offline")
        async with self.writer_lock:
            self.writer.write(json.dumps(command, separators=(",", ":")).encode() + b"\n")
            await self.writer.drain()

    def _for_device(self, event: dict, device_id: str) -> dict:
        if event.get("type") in {"ready", "status", "auth", "account_control"}:
            event = self._account_for_device(event, device_id)
        if event.get("delivery_id"):
            event = {**event, "delivery_id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"jochen:delivery:{device_id}:{event['delivery_id']}"))}
        key = (int(event.get("account_index", -1)), str(event.get("call_id") or ""))
        owner = self.owners.get(key)
        if event.get("type") == "call" and event.get("direction") != "outgoing" and device_id in self.skipped_devices.get(key, set()):
            return {**event, "state": "ended", "reason": "device_busy"}
        if owner and owner != device_id and event.get("type") == "call" and event.get("state") in {"answering", "connected"}:
            return {**event, "state": "ended", "reason": "answered_elsewhere"}
        return event

    def _enqueue(self, device_id: str, event: dict) -> None:
        connection = self.connections.get(device_id)
        if not connection:
            return
        ws, queue = connection
        if queue.full():
            if event.get("type") == "call_audio":
                return
            # Disconnect a stalled client so it reconnects and gets a fresh snapshot.
            asyncio.create_task(ws.close(code=1013, message=b"client too slow"))
            return
        queue.put_nowait(self._for_device(event, device_id))

    async def handle_event(self, source: dict) -> bool:
        """Publish monitor events, returning whether the call belongs to mobile."""
        event = dict(source)
        kind = event.get("type")
        if self.reloading and kind in {"call", "call_audio", "call_media"}:
            return True
        if kind == "sms":
            event["delivery_id"] = str(uuid.uuid4())
        account = str(event.get("account") or "")
        if kind in {"auth", "status", "ready", "account_control"} and event.get("credential_revision") and event["credential_revision"] != credential_revision(self.account_definitions.get(account, {})):
            return True
        index = int(event.get("account_index", -1))
        key = (index, str(event.get("call_id") or ""))
        if self.account_sessions.ignores_auth_event(event):
            return True
        if kind in {"account_control", "auth"}:
            self.account_sessions.event(event)
        if kind == "account_control":
            if event.get("state") == "rejected" and event.get("error_code") not in {"authentication_expired", "session_replaced"}:
                return True
            owner_status = self.account_sessions.status(account)
            if event.get("state") == "resuming" and owner_status is None and account in self.accounts:
                self.accounts[account].pop("blocked_reason", None)
            elif event.get("state") == "paused" and (owner_status or {}).get("error_code") == "local_ownership":
                self.accounts[account].pop("blocked_reason", None)
            event = {**event, "state": "paused" if owner_status else "connecting", "error_code": (owner_status or {}).get("error_code", "")}
        if kind == "call_media":
            owner = self.owners.get(key)
            call = self.calls.get(key)
            if not owner or call is None or key not in self.mobile_calls:
                return True
            revision = event.get("media_revision")
            if type(revision) is not int or revision <= 0 or event.get("state") not in {"offer", "relay"}:
                return True
            previous = self.media_routes.get(key)
            if previous and (
                revision < previous["media_revision"]
                or (revision == previous["media_revision"] and previous["state"] == "relay" and event["state"] == "offer")
            ):
                return True
            if previous and revision == previous["media_revision"] and event["state"] == "offer":
                for field in ("ready", "fallback_pending"):
                    if field in previous:
                        event[field] = previous[field]
            call["media_mode"] = "direct_mobile" if event["state"] == "offer" else "relay"
            self.media_routes[key] = event
            self._enqueue(owner, event)
            return True
        if merged := merge_account_event(self.accounts, event):
            if ownership := self.account_sessions.status(account):
                merged.update(ownership)
                if event.get("type") == "ready" or (event.get("type") == "auth" and ownership.get("error_code") in {"authentication_expired", "session_replaced"}):
                    event["type"] = "status"
            event = mobile_account_event(event, merged)
        subscribers = [(device_id, device) for device_id, device in self.devices.items() if account in device.get("accounts", [])]
        fresh_call = False
        if kind == "call":
            event["call_uuid"] = str(uuid.uuid5(uuid.NAMESPACE_URL, f"jochen:{account}:{key[1]}"))
            previous = self.calls.get(key)
            event["delivery_id"] = (previous or {}).get("delivery_id") or str(uuid.uuid4())
            if previous and not event.get("peer"):
                event["peer"] = previous.get("peer", "")
            fresh_call = previous is None and event.get("state") == "ringing" and event.get("direction") != "outgoing"
            if fresh_call and self.incoming_route(account) == "ios":
                self.mobile_calls.add(key)
            outgoing_key = (index, str(event.get("request_id") or ""))
            if outgoing_key in self.outgoing:
                self.owners[key] = self.outgoing[outgoing_key]
                self.mobile_calls.add(key)
                # The monitor first emits preparing with call_id=0, then assigns
                # the provider ID. Do not retain the provisional call forever.
                if key[1] not in {"", "0"}:
                    for old_key, old_event in list(self.calls.items()):
                        if old_key[0] == index and old_key != key and old_event.get("request_id") == event.get("request_id"):
                            self.calls.pop(old_key, None)
                            self.owners.pop(old_key, None)
                            self.mobile_calls.discard(old_key)
                            self.media_routes.pop(old_key, None)
            self.calls[key] = event
        mobile_call = key in self.mobile_calls
        for device_id, device in subscribers:
            if kind == "call_audio" and self.owners.get(key) != device_id:
                continue
            if kind == "call_audio" and self.calls.get(key, {}).get("media_mode") == "direct_mobile":
                continue
            if kind in {"call", "call_audio"} and not mobile_call:
                continue
            if kind in {"call", "call_audio"} and event.get("direction") != "outgoing" and self.calls.get(key, {}).get("direction") != "outgoing" and account not in self._incoming_accounts(device):
                continue
            self._enqueue(device_id, event)
            delivery_id = self._for_device(event, device_id).get("delivery_id", "")
            if kind == "sms" and device.get("apns_token"):
                payload = {"aps": {"alert": {"title": str(event.get("sender") or "新短信"), "body": str(event.get("text") or "")[:350]}, "sound": "default"}, "type": "sms", "event_id": str(event.get("event_id") or ""), "account": account, "sender": str(event.get("sender") or ""), "text": str(event.get("text") or "")[:350]}
                if isinstance(event.get("message_key"), str) and event["message_key"]:
                    payload["message_key"] = event["message_key"]
                self._push(device_id, device, payload, voip=False, delivery_id=delivery_id)
            elif fresh_call and mobile_call and device.get("voip_token"):
                payload = {key: event[key] for key in ("call_uuid", "call_id", "account", "account_index", "peer") if key in event}
                payload.update(aps={}, type="call", state="ringing")
                self._push(device_id, device, payload, voip=True, delivery_id=delivery_id, call_key=key)
        recording_fallback = key in self.recording_fallbacks
        if kind == "call" and event.get("state") in TERMINAL_STATES:
            self.calls.pop(key, None)
            self.owners.pop(key, None)
            self.mobile_calls.discard(key)
            self.media_routes.pop(key, None)
            self.skipped_devices.pop(key, None)
            self.recording_fallbacks.discard(key)
            self.outgoing.pop((index, str(event.get("request_id") or "")), None)
        # The selected destination applies only to incoming calls. Outgoing
        # calls and their audio follow the client that initiated them.
        return mobile_call or (
            self.incoming_route(account) == "ios" and not recording_fallback
            and kind == "call"
            and event.get("direction") != "outgoing"
        )

    def _push(self, device_id: str, device: dict, payload: dict, *, voip: bool, delivery_id: str, call_key: tuple[int, str] | None = None) -> None:
        if not self.config.apns.enabled:
            return
        key = (device_id, delivery_id)
        task = asyncio.create_task(self._push_after_ack(device_id, dict(device), payload, voip=voip, delivery_id=delivery_id, call_key=call_key))
        self.pending_pushes[key] = task
        self.push_tasks.add(task)
        if voip:
            self.voip_push_tasks.add(task)

        def finished(completed: asyncio.Task) -> None:
            self.push_tasks.discard(completed)
            self.voip_push_tasks.discard(completed)
            if self.pending_pushes.get(key) is completed:
                self.pending_pushes.pop(key, None)

        task.add_done_callback(finished)

    async def _push_after_ack(self, device_id: str, device: dict, payload: dict, *, voip: bool, delivery_id: str, call_key: tuple[int, str] | None) -> None:
        await asyncio.sleep(PUSH_ACK_TIMEOUT)
        self.pending_pushes.pop((device_id, delivery_id), None)
        if voip and (self.calls.get(call_key, {}).get("state") != "ringing" or call_key in self.owners or device_id in self.skipped_devices.get(call_key, set())):
            return
        await self._send_push(device_id, device, payload, voip=voip)

    async def _send_push(self, device_id: str, device: dict, payload: dict, *, voip: bool) -> None:
        field = "voip_token" if voip else "apns_token"
        current = self.devices.get(device_id)
        if (
            current is None
            or payload.get("account") not in current.get("accounts", [])
            or current.get(field) != device.get(field)
            or current.get("environment") != device.get("environment")
            or (voip and self.reloading)
            or (voip and (payload.get("account") not in self._incoming_accounts(current) or self.incoming_route(str(payload.get("account") or "")) != "ios"))
        ):
            return
        try:
            await self.provider.send(device[field], device["environment"], payload, voip=voip)
        except APNsError as error:
            log.warning("%s", error)
            if error.reason in {"Unregistered", "BadDeviceToken"}:
                current = self.devices.get(device_id)
                if current and current.get(field) == device[field] and current.get("environment") == device["environment"]:
                    current[field] = ""
                    self._save_devices()
        except Exception as error:
            log.warning("APNs delivery failed: %s", type(error).__name__)

    def _save_devices(self) -> None:
        _atomic_json(self.config.mobile.devices, self.devices)

    def status(self) -> dict:
        return {"enabled": self.config.mobile.enabled, "connected_devices": len(self.connections), "devices": [
            {"device_id": device_id, "name": device.get("name", "iPhone"), "accounts": [account for account in device.get("accounts", []) if account in self.accounts], "incoming_accounts": self._incoming_accounts(device), "environment": device.get("environment", ""), "last_seen": device.get("last_seen", 0), "connected": device_id in self.connections, "apns_registered": bool(device.get("apns_token")), "voip_registered": bool(device.get("voip_token")), "media_state": self._device_media_state(device_id)}
            for device_id, device in self.devices.items()
        ]}

    def _device_media_state(self, device_id: str) -> str:
        if any(owner.get("device_id") == device_id for owner in self.account_sessions.owners.values()):
            return "local_session" if device_id in self.connections else "local_session_offline"
        for key, owner in self.owners.items():
            if owner != device_id or key not in self.calls:
                continue
            if device_id not in self.connections:
                return "reconnecting"
            route = self.media_routes.get(key)
            if route and route.get("state") == "offer":
                if route.get("fallback_pending"):
                    return "switching"
                return "direct" if route.get("ready") else "connecting"
            if self.calls[key].get("media_mode") == "direct_mobile":
                return "connecting"
            if self.calls[key].get("state") in {"connected", "answering", "dialing", "ringing"}:
                return "relay"
        return ""

    async def close(self) -> None:
        self.reloading = True
        self.writer = None
        self.account_sessions.monitor_changed()
        # VoIP invitations belong to the bridge that is stopping. SMS already
        # entered in the delivery store must finish their APNs fallback instead
        # of being silently cancelled by a settings reload.
        for task in list(self.voip_push_tasks):
            task.cancel()
        for ws, _ in list(self.connections.values()):
            await ws.close(code=1001, message=b"server restarting")
        self.connections.clear()
        tasks = list(self.disconnects.values())
        if self.session_watchdog is not None:
            tasks.append(self.session_watchdog)
            self.session_watchdog = None
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        if self.push_tasks:
            await asyncio.gather(*list(self.push_tasks), return_exceptions=True)
        self.disconnects.clear()
        self.pending_pushes.clear()
        self.media_routes.clear()
        await self.provider.close()

"""Durable account ownership while an iPhone runs the provider session."""

from __future__ import annotations

import asyncio
import json
import pathlib
import time
import uuid
from collections.abc import Awaitable, Callable


class SessionError(Exception):
    def __init__(self, status: int, code: str, message: str) -> None:
        super().__init__(message)
        self.status, self.code = status, code


class AccountSessions:
    def __init__(self, path: pathlib.Path, save: Callable, write: Callable[[dict], Awaitable[None]], accounts: dict, busy: Callable[[str], bool]) -> None:
        self.path, self.save, self.write, self.accounts, self.busy = path, save, write, accounts, busy
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            value = {}
        # A corrupt ownership file must not silently allow the server to log in
        # over a phone. Both this loader and the monitor fail visibly instead.
        self.owners: dict[str, dict] = value.get("accounts", {})
        self.released: dict[str, dict] = value.get("released", {})
        if not isinstance(self.owners, dict) or not isinstance(self.released, dict):
            raise ValueError("账户接管状态文件无效")
        self.locks: dict[str, asyncio.Lock] = {}
        self.pending: dict[str, tuple[str, str, dict, asyncio.Future, dict | None]] = {}
        self.confirmed: set[str] = set()
        self.timeout = 12.0
        self.lease_seconds = 180.0
        self.ready_windows: dict[str, str] = {}
        # A restarted server gives an already active phone time to reconnect.
        # Older clients do not opt in and retain their explicit-return behavior.
        self.activity: dict[str, tuple[float, bool | None]] = {
            account: (time.monotonic() + self.lease_seconds, None)
            for account, owner in self.owners.items() if owner.get("lease_seconds") == 180
        }

    def _persist(self) -> None:
        self.save(self.path, {"accounts": self.owners, "released": self.released})

    def monitor_changed(self) -> None:
        self.confirmed.clear()
        for _, _, _, waiter, _ in self.pending.values():
            if not waiter.done():
                waiter.set_exception(SessionError(503, "monitor_unavailable", "服务器连接正在恢复，请重试"))
        self.pending.clear()

    @staticmethod
    def _same(record: dict | None, device_id: str, session_id: str) -> bool:
        return record is not None and record.get("device_id") == device_id and record.get("session_id") == session_id

    def status(self, account: str) -> dict | None:
        owner = self.owners.get(account)
        if owner is None:
            return None
        return {"state": "paused", "error_code": "local_ownership" if owner.get("device_id") else "session_replaced"}

    def reception_status(self, account: str, device_id: str) -> dict[str, str]:
        owner = self.owners.get(account)
        if owner is None:
            return {"reception_owner": "server"}
        if not owner.get("device_id"):
            return {"reception_owner": "unknown"}
        if owner["device_id"] != device_id:
            return {"reception_owner": "other_device"}
        return {"reception_owner": "this_device", "restore_session_id": owner["session_id"]}

    async def acquire(self, account: str, device_id: str, session_id: str, *, leased: bool = False) -> None:
        async with self.locks.setdefault(account, asyncio.Lock()):
            owner = self.owners.get(account)
            if owner and owner.get("device_id") and not self._same(owner, device_id, session_id):
                raise SessionError(409, "session_owned", "该号码已由另一台手机接管")
            if self._same(self.released.get(account), device_id, session_id):
                raise SessionError(409, "session_finished", "本次接管已结束，请重新拨号")
            if self.busy(account):
                raise SessionError(409, "account_busy", "该号码正在通话，请稍后重试")
            if self._same(owner, device_id, session_id) and account in self.confirmed:
                if leased and owner.get("lease_seconds") != 180:
                    owner["lease_seconds"] = 180
                    self._persist()
                    self.activity[account] = (time.monotonic() + self.lease_seconds, None)
                return
            record = {"device_id": device_id, "session_id": session_id, "started_at": int(time.time())}
            if leased:
                record["lease_seconds"] = 180
            self.owners[account] = record
            try:
                self._persist()  # Must reach disk before the server stops its session.
            except OSError:
                if owner is None:
                    self.owners.pop(account, None)
                else:
                    self.owners[account] = owner
                raise
            if leased and account not in self.activity:
                self.activity[account] = (time.monotonic() + self.lease_seconds, None)
            await self._control(account, "account_suspend", record, previous=owner)

    async def release(self, account: str, device_id: str, session_id: str, *, force: bool = False) -> None:
        async with self.locks.setdefault(account, asyncio.Lock()):
            owner = self.owners.get(account)
            if owner is None:
                # An offline phone may finish before it ever reported acquire.
                # The server already owns this account: do not touch its worker
                # or any new incoming call just to acknowledge the return.
                return
            if not force and owner.get("device_id") and not self._same(owner, device_id, session_id):
                raise SessionError(409, "session_mismatch", "只能结束这台手机发起的接管")
            if self.busy(account):
                raise SessionError(409, "account_busy", "该号码正在通话，请结束后重试")
            await self._control(account, "account_resume", owner)

    def report_activity(self, account: str, device_id: str, session_id: str, *, active: bool, ready_id: str = "") -> None:
        owner = self.owners.get(account)
        if not self._same(owner, device_id, session_id):
            raise SessionError(409, "session_mismatch", "本次接管已结束")
        if any(value[0] == account and value[1] == "account_resume" for value in self.pending.values()):
            raise SessionError(409, "session_mismatch", "本次接管已结束")
        if owner.get("lease_seconds") != 180:
            return
        deadline, was_active = self.activity.get(account, (time.monotonic() + self.lease_seconds, None))
        # Only a real call renews ownership. Polling an idle dialer or a socket
        # ping cannot keep the provider account suspended indefinitely.
        new_ready_window = not active and ready_id and self.ready_windows.get(account) != ready_id
        if active or was_active is not False or new_ready_window:
            deadline = time.monotonic() + self.lease_seconds
        if new_ready_window:
            self.ready_windows[account] = ready_id
        self.activity[account] = (deadline, active)

    async def reclaim_expired(self) -> None:
        for account, (deadline, _) in list(self.activity.items()):
            if deadline > time.monotonic() or account not in self.accounts:
                continue
            async with self.locks.setdefault(account, asyncio.Lock()):
                owner = self.owners.get(account)
                latest = self.activity.get(account)
                if owner is None or owner.get("lease_seconds") != 180:
                    self.activity.pop(account, None)
                    continue
                if latest is None or latest[0] > time.monotonic() or self.busy(account):
                    continue
                if any(value[0] == account for value in self.pending.values()):
                    continue
                try:
                    await self._control(account, "account_resume", owner)
                except SessionError:
                    # A stopped monitor cannot take ownership. Retry after it
                    # returns; retain the durable pause until its explicit ACK.
                    continue

    async def _control(self, account: str, command: str, record: dict, *, previous: dict | None = None) -> None:
        request_id = str(uuid.uuid4())
        waiter = asyncio.get_running_loop().create_future()
        # The HTTP caller can time out or disconnect before its monitor ACK.
        waiter.add_done_callback(lambda done: done.exception() if not done.cancelled() else None)
        self.pending[request_id] = (account, command, record, waiter, previous)
        try:
            await self.write({"type": command, "account_index": self.accounts[account]["account_index"], "request_id": request_id})
            await asyncio.wait_for(asyncio.shield(waiter), self.timeout)
        except asyncio.TimeoutError as error:
            raise SessionError(503, "handoff_pending", "接管确认尚未完成，请重试") from error
        except (RuntimeError, ConnectionError, OSError) as error:
            self.pending.pop(request_id, None)
            raise SessionError(503, "monitor_unavailable", "服务器连接尚未就绪，请重试") from error
        finally:
            # Keep timed-out commands until their eventual ACK (or monitor
            # replacement), so a late resume cannot leave a stale pause on disk.
            if waiter.done():
                self.pending.pop(request_id, None)

    def event(self, event: dict) -> None:
        if event.get("type") != "account_control":
            return
        account = str(event.get("account") or "")
        if account not in self.accounts:
            return
        state = event.get("state")
        pending = self.pending.get(str(event.get("request_id") or ""))
        if pending is not None and pending[0] != account:
            return
        if state == "paused":
            if account not in self.owners:
                self.owners[account] = {"device_id": "", "session_id": "", "started_at": int(time.time())}
                self._persist()
            self.confirmed.add(account)
        elif state == "resuming" and pending is not None:
            _, command, record, _, _ = pending
            if command == "account_resume" and self.owners.get(account) is record:
                previous_release = self.released.get(account)
                self.released[account] = {"device_id": record.get("device_id", ""), "session_id": record.get("session_id", "")}
                self.owners.pop(account, None)
                try:
                    self._persist()
                except OSError:
                    self.owners[account] = record
                    if previous_release is None:
                        self.released.pop(account, None)
                    else:
                        self.released[account] = previous_release
                    raise
                self.confirmed.discard(account)
                self.activity.pop(account, None)
                self.ready_windows.pop(account, None)
        if pending is None:
            return
        _, command, record, waiter, previous = pending
        if state == "rejected":
            code = "account_busy" if event.get("error_code") == "call_in_progress" else "handoff_pending"
            if code == "account_busy" and command == "account_suspend" and self.owners.get(account) is record:
                # Process a definitive rejection even if its HTTP caller already
                # timed out. No pause happened, so this new intent is withdrawn.
                if previous is None:
                    self.owners.pop(account, None)
                    self.activity.pop(account, None)
                else:
                    self.owners[account] = previous
                try:
                    self._persist()
                except OSError:
                    self.owners[account] = record
                    raise
            error = SessionError(409 if code == "account_busy" else 503, code, "该号码正在通话，请稍后重试" if code == "account_busy" else "接管正在处理，请稍后重试")
            if not waiter.done():
                waiter.set_exception(error)
        elif (command == "account_suspend" and state == "paused") or (command == "account_resume" and state == "resuming"):
            if not waiter.done():
                waiter.set_result(None)
        if waiter.done():
            self.pending.pop(str(event.get("request_id") or ""), None)

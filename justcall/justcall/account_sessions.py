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


BLOCKED_REASONS = {"authentication_expired", "session_replaced"}


class AccountSessions:
    def __init__(self, path: pathlib.Path, save: Callable, write: Callable[[dict], Awaitable[None]], accounts: dict, busy: Callable[[str], bool], credential_revision: Callable[[str], str] = lambda _: "") -> None:
        self.path, self.save, self.write, self.accounts, self.busy = path, save, write, accounts, busy
        self.credential_revision = credential_revision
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
        # The account file is written before ownership is cleared on import.
        # A restart between those writes can safely finish only that exact change.
        changed = False
        for account, owner in list(self.owners.items()):
            if not owner.get("device_id") and not owner.get("blocked_reason"):
                owner.update(blocked_reason="session_replaced", credential_revision=self.credential_revision(account))
                changed = True
            if (account in self.accounts and self.credential_revision(account)
                    and owner.get("blocked_reason") in BLOCKED_REASONS
                    and not owner.get("device_id")
                    and owner.get("credential_revision") is not None
                    and owner.get("credential_revision") != self.credential_revision(account)):
                self.owners.pop(account)
                changed = True
        if changed:
            self._persist()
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
        reason = owner.get("blocked_reason")
        return {"state": "paused", "error_code": reason or ("local_ownership" if owner.get("device_id") else "session_replaced"),
                **({"auth_expired": True} if reason == "authentication_expired" else {})}

    def reception_status(self, account: str, device_id: str) -> dict[str, str]:
        owner = self.owners.get(account)
        if owner is None:
            return {"reception_owner": "server"}
        if not owner.get("device_id"):
            return {"reception_owner": "unknown"}
        if owner["device_id"] != device_id:
            return {"reception_owner": "other_device"}
        return {"reception_owner": "this_device", "restore_session_id": owner["session_id"]}

    async def acquire(self, account: str, device_id: str, session_id: str, *, leased: bool = False, user_initiated: bool = False, validate: Callable[[], None] | None = None) -> None:
        async with self.locks.setdefault(account, asyncio.Lock()):
            # A request can wait behind another handoff after its initial
            # authorization. Check again before changing durable ownership.
            if validate is not None:
                validate()
            owner = self.owners.get(account)
            if owner and owner.get("blocked_reason") and not user_initiated:
                raise SessionError(409, owner["blocked_reason"], "此号码已暂停，请重新登录或主动接管")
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

    async def release(self, account: str, device_id: str, session_id: str, *, force: bool = False, explicit_restore: bool = False, validate: Callable[[], None] | None = None) -> None:
        async with self.locks.setdefault(account, asyncio.Lock()):
            # A request can wait behind another handoff after its initial
            # authorization. Check again before changing durable ownership.
            if validate is not None:
                validate()
            owner = self.owners.get(account)
            if owner is None:
                # An offline phone may finish before it ever reported acquire.
                # The server already owns this account: do not touch its worker
                # or any new incoming call just to acknowledge the return.
                return
            if owner.get("blocked_reason") and not force and not explicit_restore:
                raise SessionError(409, owner["blocked_reason"], "此号码已暂停，请重新登录或主动恢复服务器接听")
            if not force and owner.get("device_id") and not self._same(owner, device_id, session_id):
                raise SessionError(409, "session_mismatch", "只能结束这台手机发起的接管")
            if self.busy(account):
                raise SessionError(409, "account_busy", "该号码正在通话，请结束后重试")
            await self._control(account, "account_resume", owner, validate_credentials=not (force or explicit_restore))

    def _block(self, account: str, reason: str, *, device_id: str = "", session_id: str = "") -> dict:
        previous = self.owners.get(account)
        previous_release = self.released.get(account)
        record = {"device_id": "", "session_id": "", "started_at": int(time.time()),
                  "blocked_reason": reason, "credential_revision": self.credential_revision(account),
                  "invalidated_device_id": device_id or (previous or {}).get("device_id") or (previous or {}).get("invalidated_device_id", ""),
                  "invalidated_session_id": session_id or (previous or {}).get("session_id") or (previous or {}).get("invalidated_session_id", "")}
        self.owners[account] = record
        if previous and previous.get("device_id"):
            self.released[account] = {"device_id": previous["device_id"], "session_id": previous["session_id"]}
        try:
            self._persist()
        except OSError:
            if previous is None:
                self.owners.pop(account, None)
            else:
                self.owners[account] = previous
            if previous_release is None:
                self.released.pop(account, None)
            else:
                self.released[account] = previous_release
            raise
        self.activity.pop(account, None)
        self.ready_windows.pop(account, None)
        return record

    async def invalidate(self, account: str, device_id: str, session_id: str, *, reason: str, revision: str, validate: Callable[[], None] | None = None) -> None:
        async with self.locks.setdefault(account, asyncio.Lock()):
            # A request can wait behind another handoff after its initial
            # authorization. Check again before changing durable ownership.
            if validate is not None:
                validate()
            if not isinstance(reason, str) or reason not in BLOCKED_REASONS:
                raise SessionError(400, "invalid_reason", "暂停原因无效")
            if not revision or revision != self.credential_revision(account):
                raise SessionError(409, "credentials_changed", "服务器账户已更新")
            owner = self.owners.get(account)
            if owner and owner.get("device_id"):
                if not self._same(owner, device_id, session_id):
                    raise SessionError(409, "session_mismatch", "本次接管已结束")
            elif owner and owner.get("blocked_reason"):
                if session_id and (owner.get("invalidated_device_id") != device_id or owner.get("invalidated_session_id") != session_id):
                    raise SessionError(409, "session_mismatch", "本次接管已结束")
                if account in self.confirmed:
                    return
            elif session_id:
                # The old local session may already have been returned or
                # replaced; only a current server-held report omits the UUID.
                raise SessionError(409, "session_mismatch", "本次接管已结束")
            confirmed = account in self.confirmed
            record = self._block(account, reason, device_id=device_id, session_id=session_id)
            if not confirmed:
                await self._control(account, "account_suspend", record)

    def credentials_updated(self, revisions: dict[str, str]) -> None:
        removed = {account: owner for account, owner in self.owners.items()
                   if account in revisions and not owner.get("device_id")
                   and owner.get("blocked_reason") in BLOCKED_REASONS
                   and revisions[account] and revisions[account] != owner.get("credential_revision")}
        if not removed:
            return
        for account in removed:
            self.owners.pop(account)
        try:
            self._persist()
        except OSError:
            self.owners.update(removed)
            raise
        self.confirmed.difference_update(removed)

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

    async def ensure_blocked_paused(self) -> None:
        for account in list(self.owners):
            if account not in self.accounts:
                continue
            async with self.locks.setdefault(account, asyncio.Lock()):
                owner = self.owners.get(account)
                if not owner or not owner.get("blocked_reason") or account in self.confirmed or self.busy(account):
                    continue
                if any(value[0] == account for value in self.pending.values()):
                    continue
                try:
                    await self._control(account, "account_suspend", owner)
                except SessionError:
                    # Keep the durable block through an outage or an active
                    # call; a later tick can stop the now-idle worker safely.
                    continue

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
                    await self._control(account, "account_resume", owner, validate_credentials=True)
                except SessionError:
                    # A stopped monitor cannot take ownership. Retry after it
                    # returns; retain the durable pause until its explicit ACK.
                    continue

    async def _control(self, account: str, command: str, record: dict, *, previous: dict | None = None, validate_credentials: bool = False) -> None:
        request_id = str(uuid.uuid4())
        waiter = asyncio.get_running_loop().create_future()
        # The HTTP caller can time out or disconnect before its monitor ACK.
        waiter.add_done_callback(lambda done: done.exception() if not done.cancelled() else None)
        self.pending[request_id] = (account, command, record, waiter, previous)
        try:
            await self.write({"type": command, "account_index": self.accounts[account]["account_index"], "request_id": request_id, **({"validate_credentials": True} if validate_credentials else {})})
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

    def ignores_auth_event(self, event: dict) -> bool:
        account = str(event.get("account") or "")
        owner = self.owners.get(account)
        # HTTP maintenance is independent of the paused Router worker. Its old
        # check cannot revoke a phone's confirmed session. Returning ownership
        # performs a fresh check and handles its matching rejection instead.
        return (event.get("type") == "auth" and bool(owner and owner.get("device_id"))
                and not any(value[0] == account and value[1] == "account_resume" for value in self.pending.values()))

    def event(self, event: dict) -> None:
        if self.ignores_auth_event(event):
            return
        account = str(event.get("account") or "")
        if account not in self.accounts:
            return
        if event.get("credential_revision") and event["credential_revision"] != self.credential_revision(account):
            return
        state = event.get("state")
        if event.get("type") == "auth":
            if state == "expired":
                self._block(account, "authentication_expired")
            return
        if event.get("type") != "account_control":
            return
        pending = self.pending.get(str(event.get("request_id") or ""))
        if pending is not None and pending[0] != account:
            return
        if state == "paused":
            if event.get("error_code") in BLOCKED_REASONS:
                self._block(account, event["error_code"])
            if account not in self.owners:
                self._block(account, "session_replaced")
            self.confirmed.add(account)
        elif state == "resuming" and pending is not None:
            _, command, record, _, _ = pending
            if command == "account_resume" and self.owners.get(account) is record:
                previous_release = self.released.get(account)
                self.released[account] = {"device_id": record.get("device_id") or record.get("invalidated_device_id", ""), "session_id": record.get("session_id") or record.get("invalidated_session_id", "")}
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
            if event.get("error_code") in BLOCKED_REASONS and self.owners.get(account) is record:
                self._block(account, event["error_code"])
            code = (event.get("error_code") if event.get("error_code") in BLOCKED_REASONS | {"credential_check_failed"}
                    else "account_busy" if event.get("error_code") == "call_in_progress" else "handoff_pending")
            if code == "account_busy" and command == "account_suspend" and not record.get("blocked_reason") and self.owners.get(account) is record:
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
            error = SessionError(409 if code in BLOCKED_REASONS | {"account_busy"} else 503, code, "该号码正在通话，请稍后重试" if code == "account_busy" else "接管正在处理，请稍后重试")
            if not waiter.done():
                waiter.set_exception(error)
        elif (command == "account_suspend" and state == "paused") or (command == "account_resume" and state == "resuming"):
            if not waiter.done():
                waiter.set_result(None)
        if waiter.done():
            self.pending.pop(str(event.get("request_id") or ""), None)

"""Account connection and authentication state, shared by web and mobile views."""

from __future__ import annotations

from typing import Any

from .accounts import account_key


CONNECTION_STATES = {"connecting", "reconnecting", "online", "failed", "offline", "paused"}
CONNECTION_ERRORS = {"connection_failed", "configuration_required", "bridge_stopped", "local_ownership", "session_replaced", "authentication_expired"}


def initial_account_state(account: dict, index: int) -> dict[str, Any]:
    return {
        "account": account_key(account), "account_index": index,
        "state": "paused" if account.get("login_expired") is True else "offline",
        "auth_expired": account.get("login_expired") is True,
        "error_code": "authentication_expired" if account.get("login_expired") is True else "",
        **({"blocked_reason": "authentication_expired"} if account.get("login_expired") is True else {}),
    }


def merge_account_event(accounts: dict[str, dict], event: dict) -> dict | None:
    account = accounts.get(str(event.get("account") or ""))
    kind = event.get("type")
    if account is None or kind not in {"ready", "status", "auth", "balance", "account_control"}:
        return None
    if kind == "account_control" and event.get("state") == "rejected":
        return None
    if kind == "auth":
        if event.get("state") == "expired":
            account.pop("auth_validated", None)
            account.update(auth_expired=True, blocked_reason="authentication_expired", state="paused", error_code="authentication_expired")
        elif event.get("state") == "valid":
            if account.get("blocked_reason"):
                # Credential validation arrives before the resume ACK.
                account["auth_validated"] = True
            else:
                account["auth_expired"] = False
        return account
    if kind == "balance":
        for key in ("remaining_minutes", "total_minutes"):
            if key in event:
                account[key] = event[key]
        return account
    state = "online" if kind == "ready" else event.get("state")
    if kind == "account_control" and state == "paused" and event.get("error_code") in {"authentication_expired", "session_replaced"}:
        account["blocked_reason"] = event["error_code"]
        if event["error_code"] == "authentication_expired":
            account.pop("auth_validated", None)
            account["auth_expired"] = True
    elif kind == "account_control" and state == "resuming":
        account.pop("blocked_reason", None)
        if account.pop("auth_validated", False):
            account["auth_expired"] = False
    if account.get("blocked_reason"):
        account.update(state="paused", error_code=account["blocked_reason"])
        return account
    if state == "resuming":
        state = "connecting"
    if state not in CONNECTION_STATES:
        # Older monitors only sent a status error, without a state field.
        state = "failed" if event.get("error") else "online"
    account["state"] = state
    code = event.get("error_code")
    account["error_code"] = (
        code if code in CONNECTION_ERRORS else "connection_failed"
    ) if state == "failed" else (
        code if code in CONNECTION_ERRORS else ""
    ) if state in {"offline", "paused"} else ""
    # Provider error details belong in the monitor log, not in account snapshots.
    account.pop("error", None)
    return account


def connection_hint(account: dict) -> str:
    code = account.get("error_code")
    if code == "session_replaced":
        return "另一端已登录，此号码已暂停。需要时可主动恢复服务器接听"
    if code == "authentication_expired":
        return "登录已失效，请在 Rindt 重新登录并同步到 Jochen"
    if code == "configuration_required":
        return "请检查服务配置"
    if code == "bridge_stopped":
        return "服务连接已断开，正在重试"
    if account.get("state") == "failed":
        return "请检查网络，系统会自动重试"
    return ""


def public_account_state(account: dict) -> dict:
    result = {
        key: account[key] for key in (
            "account", "account_index", "state", "auth_expired", "error_code",
            "remaining_minutes", "total_minutes",
        ) if key in account
    }
    result.setdefault("auth_expired", False)
    result.setdefault("error_code", "")
    if hint := connection_hint(account):
        result["error"] = hint
    return result


def mobile_account_event(event: dict, account: dict) -> dict:
    result = {**event, "auth_expired": bool(account.get("auth_expired"))}
    result.pop("error", None)
    if event.get("type") in {"ready", "status", "account_control"}:
        result.update(state=account["state"], error_code=account.get("error_code", ""))
        if hint := connection_hint(account):
            result["error"] = hint
    elif event.get("type") == "auth":
        result["error_code"] = "authentication_expired" if account.get("auth_expired") else ""
    return result

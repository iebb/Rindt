from __future__ import annotations

import json
import hashlib
import os
import pathlib
import re
import tempfile


MAX_ACCOUNT_IMPORT_BYTES = 512 * 1024
INCOMING_ROUTES = {"default", "ios", "telegram", "none"}


def load_configured_account_document(path: pathlib.Path) -> tuple[dict, list[dict]]:
    """A server without an account file is waiting for its first account."""
    if not path.exists():
        document = {"app": "rindt", "accounts": []}
        return document, document["accounts"]
    return load_account_document(path, allow_empty=True)


def load_account_document(path: pathlib.Path, *, allow_empty: bool = False) -> tuple[dict, list[dict]]:
    try:
        parsed = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ValueError("无法读取账户文件") from error
    return load_account_document_from_value(parsed, allow_empty=allow_empty)


def load_account_document_from_value(parsed: object, *, allow_empty: bool = False) -> tuple[dict, list[dict]]:
    if isinstance(parsed, list):
        document = {"app": "rindt", "accounts": parsed}
    elif isinstance(parsed, dict) and isinstance(parsed.get("accounts"), list):
        document = parsed
    else:
        raise ValueError("账户文件必须包含 accounts 数组")
    accounts = document["accounts"]
    if (not accounts and not allow_empty) or any(not isinstance(account, dict) for account in accounts):
        raise ValueError("账户文件中没有有效账户")
    seen: set[str] = set()
    for account in accounts:
        if not str(account.get("mobile", "")).strip():
            raise ValueError("每个账户都必须包含 mobile")
        number = account_key(account)
        if number in seen:
            raise ValueError(f"账户号码重复：{number}")
        seen.add(number)
        if account.get("incoming_route", "default") not in INCOMING_ROUTES:
            raise ValueError("来电接听方式无效")
    return document, accounts


def account_key(account: dict) -> str:
    explicit = str(account.get("e164") or account.get("user_id") or "").strip()
    if explicit:
        return "+" + explicit.lstrip("+")
    country = str(account.get("country_code", "")).strip().lstrip("+")
    mobile = str(account.get("mobile", "")).strip()
    return f"+{country}{mobile}"


def credential_revision(account: dict) -> str:
    token = str(account.get("http_token") or "")
    return hashlib.sha256(token.encode()).hexdigest() if token else ""


def merge_account_document(document: dict, incoming: list[dict], *, preserve_display_metadata: bool = False) -> dict:
    merged = {account_key(account): dict(account) for account in document["accounts"]}
    for account in incoming:
        key = account_key(account)
        previous = merged.get(key, {})
        updated = {**previous, **account}
        if account.get("http_token") and credential_revision(account) != credential_revision(previous):
            # A new login replaces the old expiry marker even if an older
            # exporter does not include this local-state field.
            updated["login_expired"] = account.get("login_expired") is True
        # Account exports from a new phone contain empty display fields. Keep
        # the server's names and images when renewing that phone's credentials.
        for field in ("label", "avatar_url", "icon", "accountid", "accountId", "cs_forward", "authentication_code", "device_id", "phone_uuid"):
            if not account.get(field) and previous.get(field):
                updated[field] = previous[field]
        if preserve_display_metadata:
            for field in ("label", "avatar_url", "icon"):
                if previous.get(field):
                    updated[field] = previous[field]
            # A phone credential refresh must not change the server's routing.
            if "incoming_route" in previous:
                updated["incoming_route"] = previous["incoming_route"]
            else:
                updated.pop("incoming_route", None)
        # A renewed encrypted credential must supersede any older plain value,
        # which the Go loader would otherwise prefer.
        if account.get("sip_password_enc") and not account.get("sip_password"):
            updated.pop("sip_password", None)
        elif account.get("sip_password") and not account.get("sip_password_enc"):
            updated.pop("sip_password_enc", None)
        merged[key] = updated
    return {**document, "accounts": list(merged.values())}


def validate_mobile_import(accounts: list[dict]) -> None:
    seen: set[str] = set()
    for account in accounts:
        number = account_key(account)
        country = str(account.get("country_code") or "").strip().lstrip("+")
        mobile = str(account.get("mobile") or "").strip()
        if not re.fullmatch(r"[1-9][0-9]{0,3}", country) or not re.fullmatch(r"[0-9]+", mobile):
            raise ValueError("账户号码无效")
        if not re.fullmatch(r"\+[1-9][0-9]{5,14}", number) or number != f"+{country}{mobile}":
            raise ValueError("账户号码与国家区号不一致")
        if number in seen:
            raise ValueError("账户号码重复")
        seen.add(number)
        if not isinstance(account.get("http_token"), str) or not account["http_token"].strip():
            raise ValueError("账户缺少登录凭据，请重新登录")
        if not any(isinstance(account.get(field), str) and account[field].strip() for field in ("sip_password", "sip_password_enc")):
            raise ValueError("账户缺少通话凭据，请重新登录")
        if account.get("login_expired") is True:
            raise ValueError("账户登录已过期，请重新登录")


def save_account_document(path: pathlib.Path, document: dict) -> None:
    content = json.dumps(document, ensure_ascii=False, indent=2) + "\n"
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary_name = ""
    try:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as temporary:
            temporary_name = temporary.name
            os.chmod(temporary_name, 0o600)
            temporary.write(content)
            temporary.flush()
            os.fsync(temporary.fileno())
        os.replace(temporary_name, path)
    finally:
        if temporary_name:
            pathlib.Path(temporary_name).unlink(missing_ok=True)

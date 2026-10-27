from __future__ import annotations

import asyncio
import contextlib
import dataclasses
import hmac
import html
import json
import logging
import os
import pathlib
import re
import secrets
import sqlite3
import time
from collections.abc import Awaitable, Callable
from urllib.parse import urlencode, urlsplit

from aiohttp import web
from telethon import TelegramClient
from telethon.errors import (
    FloodWaitError,
    PasswordHashInvalidError,
    PhoneCodeExpiredError,
    PhoneCodeInvalidError,
    PhonePasswordProtectedError,
    SessionPasswordNeededError,
)

from .config import (
    BarkConfig,
    Config,
    NotificationRules,
    save_config,
    validate_apns,
    validate_bark,
    validate_mobile,
    validate_runtime,
    validate_settings,
)
from .notifications import send_bark
from . import __version__
from .accounts import (
    credential_revision,
    MAX_ACCOUNT_IMPORT_BYTES,
    load_configured_account_document,
    account_key as _account_key,
    load_account_document,
    load_account_document_from_value,
    merge_account_document,
    save_account_document,
)
from .web_help import USAGE_GUIDE
from .web_sessions import AdminSessions, SESSION_SECONDS
from .account_sessions import SessionError
from .account_routes import effective_incoming_route, validate_account_routes
from .web_assets import ADMIN_SCRIPT
from .runtime_status import initial_account_state, merge_account_event, public_account_state, connection_hint


log = logging.getLogger(__name__)

COOKIE_NAME = "justcall_admin"
_FAVICON_SVG = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
<rect width="64" height="64" rx="18" fill="#137a4b"/>
<text x="32" y="43" fill="#fff" text-anchor="middle"
 font-family="Arial,Helvetica,sans-serif" font-size="32" font-weight="600">JC</text>
</svg>"""


@dataclasses.dataclass
class TelegramLogin:
    client: TelegramClient
    phone: str
    phone_code_hash: str
    session_base: pathlib.Path
    expires_at: float
    needs_password: bool = False
    authenticated: bool = False


def _set_security_headers(response: web.StreamResponse) -> None:
    response.headers["Cache-Control"] = "no-store"
    response.headers["Content-Security-Policy"] = (
        "default-src 'none'; img-src 'self' https: data:; style-src 'unsafe-inline'; "
        "script-src 'self'; connect-src 'self'; "
        "form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
    )
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"


def _parse_account_import(raw: str) -> tuple[dict, list[dict]]:
    try:
        return load_account_document_from_value(json.loads(raw))
    except json.JSONDecodeError as error:
        raise ValueError("账户 JSON 格式无效") from error


def _safe_accounts(path: pathlib.Path) -> list[dict]:
    try:
        return load_account_document(path)[1]
    except ValueError:
        return []


def _resolve_account_index(accounts: list[dict], index_value, key_value) -> int:
    if key_value is not None:
        for index, account in enumerate(accounts):
            if _account_key(account) == key_value:
                return index
        raise ValueError("账户已移除，请重新打开账户页")
    # Accept older, already-open forms. Newly rendered forms always use a key.
    index = int(str(index_value))
    if index < 0 or index >= len(accounts):
        raise ValueError("账户不存在")
    return index


class WebAdmin:
    def __init__(
        self, config: Config, on_saved: Callable[[], Awaitable[None] | None], mobile=None
    ) -> None:
        self.config = config
        self.on_saved = on_saved
        self.mobile = mobile
        self.account_states = {
            _account_key(account): initial_account_state(account, index)
            for index, account in enumerate(_safe_accounts(config.accounts))
        }
        self.calls_active: Callable[[], bool] | None = None
        self.reloading = False
        self.telegram_state = "waiting"
        self.sessions = AdminSessions(config.path.parent / ".local" / "web-sessions.sqlite3")
        self.telegram_logins: dict[str, TelegramLogin] = {}
        self.runner: web.AppRunner | None = None

    async def start(self) -> None:
        app = self.application()
        self.runner = web.AppRunner(app, access_log=log)
        await self.runner.setup()
        site = web.TCPSite(self.runner, self.config.web.host, self.config.web.port)
        await site.start()
        log.info(
            "configuration UI listening on http://%s:%d",
            self.config.web.host,
            self.config.web.port,
        )

    def application(self) -> web.Application:
        app = web.Application(client_max_size=1024 * 1024, middlewares=[self._headers])
        app.add_routes(
            [
                web.get("/", self.index),
                web.get("/favicon.svg", self.favicon),
                web.get("/assets/admin.js", self.admin_script),
                web.get("/api/admin/status", self.runtime_status),
                web.get("/accounts", self.accounts_page),
                web.get("/accounts/delete", self.delete_account_page),
                web.post("/accounts/import", self.import_accounts),
                web.post("/accounts/update", self.update_account),
                web.get("/messages", self.messages_page),
                web.get("/mobile", self.mobile_page),
                web.get("/help", self.help_page),
                web.post("/mobile/save", self.save_mobile),
                web.post("/mobile/token", self.show_mobile_token),
                web.post("/mobile/device/link", self.link_mobile_device),
                web.post("/mobile/device/revoke", self.revoke_mobile_device),
                web.get("/mobile/device", self.device_preferences_page),
                web.post("/mobile/device", self.save_device_preferences),
                web.get("/login", self.login_page),
                web.post("/login", self.login),
                web.post("/save", self.save),
                web.post("/notifications/bark/test", self.test_bark),
                web.get("/providers/telegram-user", self.telegram_user_page),
                web.post(
                    "/providers/telegram-user/send-code", self.telegram_send_code
                ),
                web.post("/providers/telegram-user/verify", self.telegram_verify),
                web.post("/providers/telegram-user/retry", self.retry_telegram),
                web.post("/logout", self.logout),
                web.get("/healthz", self.health),
            ]
        )
        if self.mobile is not None:
            self.mobile.add_routes(app)
        return app

    async def close(self) -> None:
        for login in list(self.telegram_logins.values()):
            await self._discard_telegram_login(login)
        self.telegram_logins.clear()
        if self.runner is not None:
            await self.runner.cleanup()
            self.runner = None

    @web.middleware
    async def _headers(self, request: web.Request, handler):
        try:
            response = await handler(request)
        except web.HTTPException as error:
            _set_security_headers(error)
            self._refresh_cookie(request, error)
            raise
        _set_security_headers(response)
        self._refresh_cookie(request, response)
        return response

    def _refresh_cookie(self, request: web.Request, response: web.StreamResponse) -> None:
        token = request.get("admin_session_token")
        if token and COOKIE_NAME not in response.cookies:
            self._set_session_cookie(request, response, token)

    @staticmethod
    def _set_session_cookie(request: web.Request, response: web.StreamResponse, token: str) -> None:
        response.set_cookie(
            COOKIE_NAME, token, max_age=SESSION_SECONDS, httponly=True,
            samesite="Strict", secure=request.secure,
        )

    async def health(self, _request: web.Request) -> web.Response:
        return web.json_response({"status": "ok"})

    def handle_account_event(self, event: dict) -> None:
        if self.mobile is not None:
            if self.mobile.account_sessions.ignores_auth_event(event):
                return
            revision = event.get("credential_revision")
            if revision and revision != credential_revision(self.mobile.account_definitions.get(str(event.get("account") or ""), {})):
                return
        merge_account_event(self.account_states, event)

    def set_account_connection_state(self, state: str, error_code: str = "") -> None:
        for number in self.account_states:
            self.handle_account_event({
                "type": "status", "account": number,
                "state": state, "error_code": error_code,
            })

    def _runtime_account(self, account: dict) -> dict:
        number = _account_key(account)
        ownership = self.mobile.account_sessions.status(number) if self.mobile is not None else None
        return {**public_account_state(
            {**(self.account_states.get(number) or initial_account_state(account, -1)), **(ownership or {})}
        ), "incoming_route": account.get("incoming_route", "default"), "effective_incoming_route": effective_incoming_route(self.config, account)}

    async def runtime_status(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            return web.json_response({"error": "网页登录已失效"}, status=401)
        accounts = _safe_accounts(self.config.accounts)
        return web.json_response({
            "accounts": [
                {**self._runtime_account(account), "html": self._account_live_status(account)}
                for account in accounts
            ],
            "mobile": {
                "summary": self._mobile_summary(),
                "devices_html": self._mobile_devices(session[1]),
            },
            "telegram": {"state": self.telegram_state, "html": self._telegram_runtime_html()},
        })

    def _telegram_runtime_html(self) -> str:
        label = {"waiting": "Telegram 尚未连接", "disabled": "Telegram 未启用", "connecting": "Telegram 正在连接", "online": "Telegram 已连接", "login_required": "Telegram 需要登录", "failed": "Telegram 连接失败"}.get(self.telegram_state, "Telegram 尚未连接")
        html = f'<span class="tag neutral">{label}</span>'
        if self.telegram_state == "login_required":
            html += ' <a href="/providers/telegram-user">去登录</a>'
        elif self.telegram_state == "failed":
            html += ' <button class="secondary" type="submit" formaction="/providers/telegram-user/retry" formnovalidate data-telegram-retry>重试</button>'
        return html

    async def retry_telegram(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            if _wants_json(request):
                return web.json_response({"error": "请重新登录"}, status=401)
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        try:
            self._begin_reload()
        except ValueError as error:
            if _wants_json(request):
                return web.json_response({"error": str(error)}, status=409)
            return self._page("设置", self._configuration_form(session[1], str(error)), status=409)
        self.telegram_state = "connecting"
        self._schedule_reload()
        if _wants_json(request):
            return web.json_response({"message": "正在重新连接 Telegram"})
        return self._page("设置", self._configuration_form(session[1], "", notice="正在重新连接 Telegram"))

    async def favicon(self, _request: web.Request) -> web.Response:
        return web.Response(text=_FAVICON_SVG, content_type="image/svg+xml")

    async def admin_script(self, _request: web.Request) -> web.Response:
        return web.Response(text=ADMIN_SCRIPT, content_type="text/javascript")

    async def login_page(self, request: web.Request) -> web.Response:
        if self._session(request) is not None:
            raise web.HTTPFound("/")
        return self._page("登录", self._login_form(""))

    async def login(self, request: web.Request) -> web.Response:
        form = await request.post()
        password = str(form.get("password", ""))
        if not hmac.compare_digest(
            password.encode("utf-8"), self.config.web.password.encode("utf-8")
        ):
            await asyncio.sleep(0.5)
            return self._page(
                "登录", self._login_form("密码不正确。"), status=401
            )
        token, _ = self.sessions.create(self.config.web.password)
        response = web.Response(status=303, headers={"Location": "/"})
        self._set_session_cookie(request, response, token)
        return response

    async def index(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        error = ""
        try:
            validate_runtime(self.config)
        except ValueError as runtime_error:
            error = f"通话桥接已停止：{_localized_error(runtime_error)}"
        return self._page("设置", self._configuration_form(session[1], error))

    async def accounts_page(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        try:
            _, accounts = load_configured_account_document(self.config.accounts)
            error = ""
        except ValueError as load_error:
            accounts = []
            error = str(load_error)
        return self._page(
            "账户管理", self._accounts_view(session[1], accounts, error)
        )

    async def import_accounts(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        reload_started = False
        try:
            raw = str(form.get("account_json", "")).strip()
            upload = form.get("account_file")
            if upload is not None and getattr(upload, "file", None) is not None:
                uploaded = upload.file.read(MAX_ACCOUNT_IMPORT_BYTES + 1)
                if len(uploaded) > MAX_ACCOUNT_IMPORT_BYTES:
                    raise ValueError("账户文件不能超过 512 KB")
                if uploaded:
                    raw = uploaded.decode("utf-8")
            if not raw:
                raise ValueError("请选择账户文件或粘贴导出的 JSON")
            incoming_document, incoming = _parse_account_import(raw)
            mode = str(form.get("mode", "merge"))
            if mode == "replace":
                document = incoming_document
            elif mode == "merge":
                try:
                    document, existing = load_configured_account_document(self.config.accounts)
                except ValueError:
                    document, existing = {"app": "rindt", "accounts": []}, []
                document = merge_account_document(document, incoming)
            else:
                raise ValueError("导入模式无效")
            load_account_document_from_value(document)
            validate_account_routes(self.config, document["accounts"])
            reload_started = self._begin_reload(allow_invalidated=True)
            save_account_document(self.config.accounts, document)
            if self.mobile is not None:
                self.mobile.account_sessions.credentials_updated({_account_key(account): credential_revision(account) for account in incoming})
        except (UnicodeDecodeError, ValueError, OSError) as error:
            self._abort_reload(reload_started)
            return self._page(
                "账户管理",
                self._accounts_view(session[1], _safe_accounts(self.config.accounts), str(error)),
                status=400,
            )
        self._schedule_reload()
        return self._page("账户管理", self._accounts_view(session[1], _safe_accounts(self.config.accounts), "", notice="账户已导入"))

    async def delete_account_page(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        try:
            _, accounts = load_account_document(self.config.accounts)
            index = _resolve_account_index(accounts, request.query.get("index", "-1"), request.query.get("account_key"))
        except (TypeError, ValueError, OSError) as error:
            return self._page(
                "账户管理",
                self._accounts_view(session[1], _safe_accounts(self.config.accounts), str(error)),
                status=400,
            )
        account = accounts[index]
        number = _account_number(account)
        label = str(account.get("label", "")).strip()
        description = f"{label}（{number}）" if label else number
        return self._page(
            "确认删除账户",
            f"""{self._navigation("accounts", session[1])}
            <section class="card confirm-card">
            <h1>确认删除这个账户？</h1><p class="confirm-account">{_h(description)}</p>
            <p class="muted">删除后，该账户将停止接收短信和来电。</p>
            <div class="confirm-actions"><a class="button quiet" href="/accounts">取消</a>
            <form method="post" action="/accounts/update">
              <input type="hidden" name="csrf" value="{_h(session[1])}">
              <input type="hidden" name="index" value="{index}">
              <input type="hidden" name="account_key" value="{_h(_account_key(account))}">
              <input type="hidden" name="action" value="delete">
              <input type="hidden" name="confirm" value="delete">
              <button class="danger" type="submit">确认删除</button>
            </form></div></section>""",
        )

    async def update_account(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            if _wants_json(request):
                return web.json_response({"error": "请重新登录"}, status=401)
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        reload_started = False
        route_changed = False
        try:
            document, accounts = load_account_document(self.config.accounts)
            index = _resolve_account_index(accounts, form.get("index", "-1"), form.get("account_key"))
            action = str(form.get("action", "update"))
            if action == "resume":
                if self.mobile is None:
                    raise ValueError("手机接入服务尚未启用")
                if self.reloading or self.mobile.reloading:
                    raise ValueError("服务正在更新，请稍后重试")
                if not secrets.compare_digest(str(form.get("confirm", "")), "resume"):
                    if _wants_json(request):
                        return web.json_response({"error": "请确认手机已结束通话", "code": "confirmation_required"}, status=409)
                    return self._page("恢复服务器接听", f"""{self._navigation("accounts", session[1])}
                        <section class="card confirm-card"><h1>恢复服务器接听</h1>
                        <p class="confirm-account">{_h(_account_number(accounts[index]))}</p>
                        <p>确认手机已结束通话</p>
                        <div class="confirm-actions"><a class="button quiet" href="/accounts">取消</a>
                        <form method="post" action="/accounts/update">
                          <input type="hidden" name="csrf" value="{_h(session[1])}">
                          <input type="hidden" name="account_key" value="{_h(_account_key(accounts[index]))}">
                          <input type="hidden" name="action" value="resume">
                          <input type="hidden" name="confirm" value="resume">
                          <button type="submit">确认恢复</button>
                        </form></div></section>""")
                mobile = self.mobile
                def validate_restore():
                    self._check_csrf(request, form, session[1])
                    if self.reloading or self.mobile is not mobile or mobile.reloading:
                        raise ValueError("服务正在更新，请稍后重试")
                await mobile.account_sessions.release(
                    _account_key(accounts[index]), "", "", force=True, validate=validate_restore,
                )
                if _wants_json(request):
                    return web.json_response({"message": "正在恢复服务器接听"})
                return self._page("账户管理", self._accounts_view(session[1], accounts, "", notice="正在恢复服务器接听"))
            elif action == "delete":
                if not secrets.compare_digest(str(form.get("confirm", "")), "delete"):
                    raise ValueError("请先确认删除账户")
                accounts.pop(index)
            elif action == "update":
                label = str(form.get("label", "")).strip()
                if len(label) > 100:
                    raise ValueError("账户名称不能超过 100 个字符")
                accounts[index]["label"] = label
                route = str(form.get("incoming_route", accounts[index].get("incoming_route", "default")))
                if route not in {"default", "ios", "telegram", "none"}:
                    raise ValueError("来电接听方式无效")
                route_changed = route != accounts[index].get("incoming_route", "default")
                accounts[index]["incoming_route"] = route
                validate_account_routes(self.config, accounts)
            else:
                raise ValueError("账户操作无效")
            document["accounts"] = accounts
            if action == "delete" or route_changed:
                reload_started = self._begin_reload()
            save_account_document(self.config.accounts, document)
        except (TypeError, ValueError, OSError, SessionError) as error:
            self._abort_reload(reload_started)
            if _wants_json(request):
                return web.json_response({"error": str(error)}, status=400)
            return self._page(
                "账户管理",
                self._accounts_view(session[1], _safe_accounts(self.config.accounts), str(error)),
                status=400,
            )
        if action == "delete" or route_changed:
            self._schedule_reload()
        message = "账户已删除" if action == "delete" else "接听方式已保存，正在更新连接" if route_changed else "账户名称已保存"
        if _wants_json(request):
            return web.json_response({"message": message})
        return self._page("账户管理", self._accounts_view(session[1], accounts, "", notice=message))

    async def messages_page(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            if _wants_json(request):
                return web.json_response({"error": "请重新登录"}, status=401)
            raise web.HTTPFound("/login")
        account = request.query.get("account", "").strip()
        query = request.query.get("q", "").strip()[:200]
        try:
            page = max(1, int(request.query.get("page", "1")))
        except ValueError:
            page = 1
        page_size = 10 if request.query.get("page_size") == "10" else 20
        try:
            messages, total, page = self._messages(account, query, page, page_size)
            accounts = _safe_accounts(self.config.accounts)
            error = ""
        except (OSError, sqlite3.Error) as load_error:
            messages, total, page, accounts = [], 0, 1, _safe_accounts(self.config.accounts)
            error = f"无法读取短信：{load_error}"
        if _wants_json(request):
            if error:
                return web.json_response({"error": "无法读取短信，请重试"}, status=503)
            return web.json_response({
                "html": self._message_results(messages, account, query, page, page_size, total),
                "page": page, "page_size": page_size, "total": total,
                "account": account, "q": query,
            })
        return self._page(
            "短信", self._messages_view(session[1], accounts, messages, account, query, error, page, page_size, total)
        )

    async def telegram_user_page(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        token = request.cookies.get(COOKIE_NAME, "")
        login = await self._active_telegram_login(token)
        return self._page(
            "Telegram 用户登录",
            self._telegram_user_view(session[1], login, ""),
        )

    async def mobile_page(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        return self._page("iOS 接入", self._mobile_view(session[1]))

    async def help_page(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        return self._page("使用帮助", self._navigation("help", session[1]) + USAGE_GUIDE)

    async def save_mobile(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        reload_started = False
        try:
            enabled = "mobile_enabled" in form
            token = str(form.get("mobile_api_token", "")).strip() or self.config.mobile.api_token
            bundle_id = str(form.get("apns_bundle_id", self.config.apns.bundle_id)).strip()
            if not bundle_id:
                raise ValueError("请填写 iOS 包名（Bundle ID）")
            candidate = dataclasses.replace(
                self.config,
                mobile=dataclasses.replace(self.config.mobile, enabled=enabled, api_token=token),
                apns=dataclasses.replace(self.config.apns, bundle_id=bundle_id, enabled="apns_enabled" in form),
            )
            validate_mobile(candidate)
            validate_apns(candidate.apns)
            changed = candidate != self.config
            if changed:
                reload_started = self._begin_reload()
            save_config(candidate)
        except (TypeError, ValueError, OSError) as error:
            self._abort_reload(reload_started)
            return self._page(
                "iOS 接入", self._mobile_view(session[1], _localized_error(error), form=form), status=400
            )
        self.config = candidate
        if changed:
            self._schedule_reload()
        return self._page("iOS 接入", self._mobile_view(session[1], notice="接入设置已保存"))

    async def link_mobile_device(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        try:
            if self.mobile is None or self.mobile.reloading:
                raise ValueError("手机接入正在更新，请稍后重试")
            self.mobile.link_device(str(form.get("device_key", "")).strip(), form.getall("accounts", []))
        except (ValueError, OSError) as error:
            return self._page("iOS 接入", self._mobile_view(session[1], str(error)), status=400)
        return self._page("iOS 接入", self._mobile_view(session[1], notice="设备已关联，可在 App 连接或同步号码"))

    async def revoke_mobile_device(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        try:
            if self.mobile is None or self.mobile.reloading:
                raise ValueError("手机接入正在更新，请稍后重试")
            await self.mobile.revoke_device(str(form.get("device_id", "")))
        except (ValueError, OSError) as error:
            return self._page("iOS 接入", self._mobile_view(session[1], str(error)), status=400)
        return self._page("iOS 接入", self._mobile_view(session[1], notice="设备接入已撤销"))

    async def show_mobile_token(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            if _wants_json(request):
                return web.json_response({"error": "请重新登录"}, status=401)
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        if _wants_json(request):
            return web.json_response({"token": self.config.mobile.api_token})
        return self._page("iOS 接入", self._mobile_view(session[1], reveal_token=True))

    def _device_preferences_view(self, csrf: str, device_id: str, error: str = "", notice: str = "") -> str:
        device = self.mobile.devices.get(device_id) if self.mobile is not None else None
        if device is None:
            raise web.HTTPNotFound(text="设备不存在")
        incoming = set(self.mobile._incoming_accounts(device))
        name = str(device.get("name") or "iPhone")
        choices, editable = [], []
        for number in device.get("accounts", []):
            if number not in self.mobile.accounts:
                continue
            route = self.mobile.incoming_route(number)
            display = _account_number(self.mobile.account_definitions.get(number, {"e164": number, "country_code": "86"}))
            if route == "ios":
                editable.append(number)
                choices.append(f'<input type="hidden" name="editable_accounts" value="{_h(number)}"><label class="inline-check"><input type="checkbox" name="incoming_accounts" value="{_h(number)}"{" checked" if number in incoming else ""}>{_h(display)}</label>')
            else:
                destination = "由 Telegram 接听" if route == "telegram" else "不转接"
                choices.append(f'<p>{_h(display)} <span class="muted">{destination}</span></p>')
        choices = "".join(choices)
        save = '<button type="submit">保存</button>' if editable else ''
        return f'''{self._navigation("mobile", csrf)}{_error(error)}{_notice(notice)}
            <section class="card"><h1>iPhone 来电设置</h1><p>{_h(name)} <span class="muted">{_h(device_id[-8:])}</span></p>
            <form method="post" action="/mobile/device" class="import-form" data-device-preferences>
            <input type="hidden" name="csrf" value="{_h(csrf)}"><input type="hidden" name="device_id" value="{_h(device_id)}">
            {choices or '<p>尚未关联号码</p>'}<p class="muted">在<a href="/accounts">账户页</a>选择来电去向；这里选择这台 iPhone 是否响铃。</p>
            <div class="inline-action">{save}<a href="/mobile">返回 iOS 接入</a></div>
            <span class="inline-feedback" data-inline-result role="status" hidden></span></form></section>'''

    async def device_preferences_page(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        return self._page("接听号码", self._device_preferences_view(session[1], request.query.get("device_id", "")))

    async def save_device_preferences(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            if _wants_json(request):
                return web.json_response({"error": "请重新登录"}, status=401)
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        device_id = str(form.get("device_id", ""))
        try:
            if self.mobile is None or self.mobile.reloading:
                raise ValueError("手机接入正在更新，请稍后重试")
            device = self.mobile.devices.get(device_id)
            if device is None:
                raise ValueError("设备尚未注册")
            current_editable = {number for number in device["accounts"] if number in self.mobile.accounts and self.mobile.incoming_route(number) == "ios"}
            submitted_scope = set(form.getall("editable_accounts", []))
            if submitted_scope != current_editable:
                raise ValueError("号码的接听方式已更新，请重新打开此页再保存")
            selected = form.getall("incoming_accounts", [])
            if not set(selected) <= current_editable:
                raise ValueError("只能选择由 iOS Rindt 接听的号码")
            self.mobile.set_incoming_accounts(device_id, selected)
        except (ValueError, OSError) as error:
            if _wants_json(request):
                return web.json_response({"error": str(error)}, status=400)
            return self._page("接听号码", self._device_preferences_view(session[1], device_id, str(error)), status=400)
        if _wants_json(request):
            return web.json_response({"message": "接听号码已保存"})
        return self._page("接听号码", self._device_preferences_view(session[1], device_id, notice="接听号码已保存"))

    def _mobile_summary(self) -> str:
        apns_status = "未启用"
        if self.config.apns.enabled:
            try:
                validate_apns(self.config.apns)
                apns_status = "已配置"
            except (ValueError, OSError):
                apns_status = "配置未就绪，请联系服务器管理员"
        service = "已启用" if self.config.mobile.enabled else "未启用"
        return f"接入服务：{service}；APNs：{apns_status}"

    def _mobile_devices(self, csrf: str = "") -> str:
        status = self.mobile.status() if self.mobile is not None else {"devices": []}
        rows = []
        display_numbers = {_account_key(account): _account_number(account) for account in _safe_accounts(self.config.accounts)}
        for device in status.get("devices", []):
            accounts = "、".join(display_numbers.get(account, account) for account in device.get("accounts", [])) or "尚未选择号码"
            incoming = "、".join(display_numbers.get(number, number) for number in device.get("incoming_accounts", device.get("accounts", [])) if self.mobile is not None and number in self.mobile.accounts and self.mobile.incoming_route(number) == "ios") or "不接听来电"
            preference_link = "/mobile/device?" + urlencode({"device_id": device.get("device_id", "")})
            environment = "生产 / TestFlight" if device.get("environment") == "production" else "开发测试"
            record = self.mobile.devices.get(device.get("device_id", ""), {}) if self.mobile else {}
            connected = ("等待关联" if record.get("key_hash") and not record.get("approved")
                         else "已连接" if device.get("connected") else "未连接")
            fingerprint = record.get("key_hash", "")[:10] or str(device.get("device_id", ""))[-8:]
            revoke = (f'<form method="post" action="/mobile/device/revoke"><input type="hidden" name="csrf" value="{_h(csrf)}"><input type="hidden" name="device_id" value="{_h(device.get("device_id", ""))}"><button class="danger small" type="submit">撤销</button></form>' if csrf else "")
            apns = "已注册" if device.get("apns_registered") else "未注册"
            voip = "已注册" if device.get("voip_registered") else "未注册"
            media = {
                "direct": "本机语音已连接", "connecting": "正在连接本机语音",
                "relay": "服务器转接", "switching": "正在切换服务器语音",
                "reconnecting": "等待手机重连",
                "local_session": "手机完整接管", "local_session_offline": "手机接管，等待归还",
            }.get(device.get("media_state"), "无通话")
            rows.append(f"""<tr><td data-label="设备"><div>{_h(str(device.get('name') or 'iPhone'))}<br><span class="muted">{_h(str(device.get('device_id', ''))[-8:])} {_h(environment)}</span></div></td>
                <td data-label="关联号码"><div>{_h(accounts)}<br><span class="muted">接听：{_h(incoming)}</span> <a href="{_h(preference_link)}">修改</a></div></td><td data-label="App 连接"><div>{connected}<br><span class="muted">{_h(fingerprint)}</span>{revoke}</div></td><td data-label="推送令牌"><div>通知：{apns}<br>来电：{voip}</div></td><td data-label="通话音频"><div>{media}</div></td></tr>""")
        return (
            '<div class="table-scroll"><table class="device-table"><thead><tr><th>设备</th><th>关联号码</th><th>App 连接</th><th>推送令牌</th><th>通话音频</th></tr></thead><tbody>'
            + "".join(rows) + "</tbody></table></div>"
            if rows else '<p class="muted">还没有设备接入。连接后会自动显示。</p>'
        )

    def _mobile_view(self, csrf: str, error: str = "", *, reveal_token: bool = False, notice: str = "", form=None) -> str:
        config = self.config
        enabled = " checked" if ("mobile_enabled" in form if form is not None else config.mobile.enabled) else ""
        apns_enabled = " checked" if ("apns_enabled" in form if form is not None else config.apns.enabled) else ""
        bundle_id = str(form.get("apns_bundle_id", config.apns.bundle_id)) if form is not None else config.apns.bundle_id
        new_token = str(form.get("mobile_api_token", "")) if form is not None else ""
        token = (
            f'<label>设备接入令牌<input readonly value="{_h(config.mobile.api_token)}" aria-label="设备接入令牌"></label>'
            if reveal_token and config.mobile.api_token else ""
        )
        account_choices = "".join(f'<label class="inline-check"><input type="checkbox" name="accounts" value="{_h(number)}">{_h(_account_number(account))}</label>'
                                  for account in _safe_accounts(config.accounts) for number in [_account_key(account)])
        return f"""{self._navigation("mobile", csrf)}{_error(error)}{_notice(notice)}
        <section class="page-intro"><h1>iOS 接入</h1></section>
        <div class="settings">
          <section class="card"><h2>设备接入</h2>
            <form method="post" action="/mobile/save" class="import-form">
              <input type="hidden" name="csrf" value="{_h(csrf)}">
              <label class="inline-check"><input name="mobile_enabled" type="checkbox"{enabled}>允许 iOS Rindt 连接</label>
              <p class="muted">每台手机在 App 获取独立设备令牌，再在下方关联号码。</p>
              <label class="inline-check"><input name="apns_enabled" type="checkbox"{apns_enabled}>启用 iOS 推送（短信、来电）</label>
              {_field("iOS 包名（Bundle ID）", "apns_bundle_id", bundle_id, placeholder="eu.badasstemple.juice", required=True)}
              <p class="muted">TestFlight 版本使用 eu.badasstemple.juice，默认使用内置推送证书，无需另外配置。</p>
              <button type="submit">保存接入设置</button>
            </form>
            <form method="post" action="/mobile/device/link" class="import-form top-gap">
              <input type="hidden" name="csrf" value="{_h(csrf)}">
              {_field("App 的设备令牌", "device_key", "", "password", placeholder="粘贴 App 显示的 rindt_… 令牌", required=True)}
              <div class="check-group">{account_choices or '<p class="muted">尚未导入号码；关联后可从手机上传账户。</p>'}</div>
              <button class="secondary" type="submit">关联设备与号码</button>
              <p class="muted">只有关联的号码可被这台手机读取、接听和同步。重新关联会替换本设备的号码范围。</p>
            </form>
          </section>
          <section class="card"><h2>连接状态</h2>
            <p data-live-mobile-summary>{_h(self._mobile_summary())}</p>
            <p class="inline-feedback" data-live-status-feedback role="status" hidden></p>
            <div data-live-devices>{self._mobile_devices(csrf)}</div><p class="muted">通知已注册不代表已允许通知，请同时检查 App 中的通知权限。手机进入后台后显示离线，不代表无法接收推送通知。</p>
          </section>
          <section class="card guide"><h2>在手机上连接</h2>
            <ol>
              <li>启用上方设备接入并保存。在 iOS Rindt 填写服务器地址，点击「获取设备令牌」。</li>
              <li>在手机填写服务提供者给出的服务器地址，例如 <code>https://jochen.example.com</code>。</li>
              <li>复制 App 的设备令牌，粘贴到本页并勾选关联号码，然后返回 App 连接。</li>
              <li>手机已验证码登录：打开「Jochen 服务器」，填写地址和令牌，上传账户。也可继续在<a href="/accounts">账户</a>页手动导入导出文件。</li>
              <li>在<a href="/">设置</a>选择默认接听方式，也可在<a href="/accounts">账户</a>页按号码选择。此选择不影响 Rindt 主动拨号，短信通知和 Bark 来电提醒可独立使用。</li>
              <li>连接时允许系统通知权限。如需后台接听，启用「系统来电（CallKit）」。曾拒绝通知权限时，在 iPhone 系统设置中重新开启。</li>
            </ol>
            <p>退出 Jochen 只移除手机上的服务器登录，服务器账户保留。手机号登录仍可独立使用；后台接听需要服务器、有效推送配置和 CallKit。</p>
            <p>关闭系统来电后，可在 App 前台接听；短信通知仍可使用。</p>
            <p>更多操作见<a href="/help">使用帮助</a>。</p>
          </section>
        </div>"""

    async def telegram_send_code(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        phone = re.sub(r"[\s()-]", "", str(form.get("phone", "")).strip())
        if not re.fullmatch(r"\+[1-9]\d{6,14}", phone):
            return self._telegram_login_error(session[1], "请输入带国家区号的电话号码，例如 +8613800000000")
        token = request.cookies.get(COOKIE_NAME, "")
        previous = self.telegram_logins.pop(token, None)
        if previous is not None:
            await self._discard_telegram_login(previous)
        login: TelegramLogin | None = None
        try:
            if self.config.api_id <= 0 or not self.config.api_key:
                raise ValueError("请先在设置中保存 Telegram 用户的 API ID 和 API Hash")
            self.config.session.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            session_base = self.config.session.parent / f"telegram-web-{secrets.token_hex(12)}"
            client = TelegramClient(str(session_base), self.config.api_id, self.config.api_key)
            login = TelegramLogin(client, phone, "", session_base, time.monotonic() + 600)
            await client.connect()
            try:
                sent = await client.send_code_request(phone)
            except (SessionPasswordNeededError, PhonePasswordProtectedError):
                login.needs_password = True
            else:
                login.phone_code_hash = sent.phone_code_hash
            self.telegram_logins[token] = login
        except FloodWaitError:
            if login is not None:
                await self._discard_telegram_login(login)
            return self._telegram_login_error(session[1], "请求过于频繁，请稍后重试")
        except Exception as error:
            if login is not None:
                await self._discard_telegram_login(login)
            log.warning(
                "Telegram web login code request failed: %s", type(error).__name__
            )
            return self._telegram_login_error(session[1], "无法发送 Telegram 登录验证码")
        await self._check_telegram_login(request, form, session[1], token, login)
        return self._page(
            "Telegram 用户登录",
            self._telegram_user_view(session[1], login, "请输入两步验证密码。" if login.needs_password else "验证码已发送。"),
        )

    async def telegram_verify(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        token = request.cookies.get(COOKIE_NAME, "")
        login = await self._active_telegram_login(token)
        if login is None:
            return self._telegram_login_error(session[1], "登录流程已失效，请重新发送验证码")
        try:
            if login.authenticated:
                pass
            elif login.needs_password:
                password = str(form.get("password", ""))
                if not password:
                    return self._telegram_login_error(
                        session[1], "请输入两步验证密码", login
                    )
                await login.client.sign_in(password=password)
            else:
                code = re.sub(r"\s", "", str(form.get("code", "")))
                if not code:
                    return self._telegram_login_error(session[1], "请输入 Telegram 验证码", login)
                await login.client.sign_in(
                    phone=login.phone,
                    code=code,
                    phone_code_hash=login.phone_code_hash,
                )
            login.authenticated = True
        except (SessionPasswordNeededError, PhonePasswordProtectedError):
            await self._check_telegram_login(request, form, session[1], token, login)
            login.needs_password = True
            return self._page(
                "Telegram 用户登录",
                self._telegram_user_view(session[1], login, "请输入两步验证密码。"),
            )
        except PhoneCodeExpiredError as error:
            await self._check_telegram_login(request, form, session[1], token, login)
            log.warning("Telegram web login code verification failed: %s", type(error).__name__)
            self.telegram_logins.pop(token, None)
            await self._discard_telegram_login(login)
            return self._telegram_login_error(session[1], "验证码已过期，请重新发送")
        except PhoneCodeInvalidError as error:
            await self._check_telegram_login(request, form, session[1], token, login)
            log.warning("Telegram web login code verification failed: %s", type(error).__name__)
            return self._telegram_login_error(session[1], "验证码不正确，请重试", login)
        except PasswordHashInvalidError:
            await self._check_telegram_login(request, form, session[1], token, login)
            return self._telegram_login_error(session[1], "两步验证密码不正确", login)
        except FloodWaitError:
            await self._check_telegram_login(request, form, session[1], token, login)
            return self._telegram_login_error(session[1], "请求过于频繁，请稍后重试", login)
        except Exception as error:
            await self._check_telegram_login(request, form, session[1], token, login)
            log.warning(
                "Telegram web login verification failed: %s", type(error).__name__
            )
            return self._telegram_login_error(session[1], "Telegram 登录失败", login)
        await login.client.disconnect()
        # Telegram RPCs and disconnect can outlive the admin's authorization or
        # be superseded by another login. Recheck immediately before replacing
        # the saved account, with no await between that check and the rename.
        await self._check_telegram_login(request, form, session[1], token, login)
        source = pathlib.Path(f"{login.session_base}.session")
        target = pathlib.Path(f"{self.config.session}.session")
        if not source.is_file():
            return self._telegram_login_error(session[1], "Telegram 会话未生成", login)
        reload_started = False
        try:
            reload_started = self._begin_reload()
            target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            os.chmod(source, 0o600)
            os.replace(source, target)
        except (ValueError, OSError) as error:
            self._abort_reload(reload_started)
            return self._telegram_login_error(session[1], str(error), login)
        self.telegram_logins.pop(token, None)
        self._remove_telegram_login_files(login.session_base)
        self._schedule_reload()
        return self._page("设置", self._configuration_form(session[1], "", notice="Telegram 用户已登录"))

    async def _check_telegram_login(self, request, form, csrf, token, login) -> None:
        try:
            self._check_csrf(request, form, csrf)
            if self.telegram_logins.get(token) is not login or login.expires_at <= time.monotonic():
                raise web.HTTPForbidden(text="Telegram 登录流程已失效，请重新登录。")
        except web.HTTPForbidden:
            if self.telegram_logins.get(token) is login:
                self.telegram_logins.pop(token, None)
            await self._discard_telegram_login(login)
            raise

    def _telegram_login_error(
        self, csrf: str, message: str, login: TelegramLogin | None = None
    ) -> web.Response:
        return self._page(
            "Telegram 用户登录",
            self._telegram_user_view(csrf, login, message, error=True),
            status=400,
        )

    async def _active_telegram_login(self, token: str) -> TelegramLogin | None:
        login = self.telegram_logins.get(token)
        if login is not None and login.expires_at <= time.monotonic():
            self.telegram_logins.pop(token, None)
            await self._discard_telegram_login(login)
            return None
        return login

    async def _discard_telegram_login(self, login: TelegramLogin) -> None:
        with contextlib.suppress(Exception):
            await login.client.disconnect()
        self._remove_telegram_login_files(login.session_base)

    @staticmethod
    def _remove_telegram_login_files(session_base: pathlib.Path) -> None:
        for suffix in (".session", ".session-journal", ".session-shm", ".session-wal"):
            pathlib.Path(f"{session_base}{suffix}").unlink(missing_ok=True)

    async def save(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        reload_started = False
        try:
            candidate = self._candidate(form)
            validate_settings(candidate)
            runtime_changed = dataclasses.replace(candidate, web=self.config.web) != self.config
            if runtime_changed:
                reload_started = self._begin_reload()
            save_config(candidate)
        except (TypeError, ValueError, OSError) as error:
            self._abort_reload(reload_started)
            return self._page(
                "设置",
                self._configuration_form(session[1], _localized_error(error), form=form),
                status=400,
            )
        if candidate.web.password != self.config.web.password:
            self.sessions.change_password(
                request.cookies.get(COOKIE_NAME, ""), session[1], candidate.web.password
            )
        self.config = candidate
        if runtime_changed:
            self._schedule_reload()
        return self._page("设置", self._configuration_form(session[1], "", notice="设置已保存"))

    async def test_bark(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            if _wants_json(request):
                return web.json_response({"error": "请重新登录"}, status=401)
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(request, form, session[1])
        try:
            bark = self._bark_candidate(form)
            validate_bark(bark, require_key=True)
            await send_bark(
                bark,
                "Jochen 测试通知",
                "Bark 推送配置正常。",
            )
        except (TypeError, ValueError, OSError, RuntimeError, asyncio.TimeoutError) as error:
            if _wants_json(request):
                return web.json_response({"error": _localized_error(error)}, status=400)
            return self._page(
                "设置",
                self._configuration_form(session[1], _localized_error(error), form=form),
                status=400,
            )
        if _wants_json(request):
            return web.json_response({"message": "测试通知已发送"})
        return self._page("设置", self._configuration_form(session[1], "", form=form, notice="测试通知已发送，设置尚未保存。"))

    async def logout(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is not None:
            form = await request.post()
            self._check_csrf(request, form, session[1])
            token = request.cookies.get(COOKIE_NAME, "")
            self.sessions.forget(token)
            login = self.telegram_logins.pop(token, None)
            if login is not None:
                await self._discard_telegram_login(login)
        response = web.Response(status=303, headers={"Location": "/login"})
        response.del_cookie(COOKIE_NAME)
        return response

    def _check_csrf(self, request: web.Request, form, expected: str) -> None:
        # Reading a slow body can yield after the initial session lookup. A
        # logout or password change during that read must revoke this request,
        # too, before it changes settings or starts a provider operation.
        session = self._session(request)
        if session is None or not secrets.compare_digest(session[1].encode(), expected.encode()):
            request.pop("admin_session_token", None)
            raise web.HTTPForbidden(text="会话已失效，请重新登录。")
        if not secrets.compare_digest(str(form.get("csrf", "")).encode(), expected.encode()):
            raise web.HTTPForbidden(text="表单已失效，请刷新页面后重试。")

    def _schedule_reload(self) -> None:
        asyncio.get_running_loop().call_later(
            0.5, lambda: asyncio.create_task(self._notify_saved())
        )

    def _begin_reload(self, *, allow_invalidated: bool = False) -> bool:
        if self.mobile is not None and any(
            owner.get("device_id") or not allow_invalidated
            for owner in self.mobile.account_sessions.owners.values()
        ):
            raise ValueError("请先结束本地接管或恢复服务器接听，再保存")
        if self.calls_active is None:
            return False  # No running bridge is attached to this admin instance.
        if self.reloading or (self.mobile is not None and self.mobile.reloading):
            raise ValueError("服务正在更新，请稍后重试")
        if self.calls_active():
            raise ValueError("请在通话结束后保存")
        self.reloading = True
        if self.mobile is not None:
            self.mobile.reloading = True
        return True

    def _abort_reload(self, started: bool) -> None:
        if started:
            self.reloading = False
            if self.mobile is not None:
                self.mobile.reloading = False

    async def _notify_saved(self) -> None:
        result = self.on_saved()
        if result is not None:
            await result

    def _session(self, request: web.Request) -> tuple[float, str] | None:
        token = request.cookies.get(COOKIE_NAME, "")
        session = self.sessions.get(token, self.config.web.password)
        if session is not None:
            request["admin_session_token"] = token
        return session

    def _messages(self, account: str, query: str, page: int, page_size: int) -> tuple[list[dict], int, int]:
        database = self.config.session.parent / "events.sqlite3"
        if not database.exists():
            return [], 0, 1
        connection = sqlite3.connect(f"{database.resolve().as_uri()}?mode=ro", uri=True)
        try:
            # Count and rows share a snapshot while incoming SMS are being saved.
            connection.execute("BEGIN")
            where = """WHERE (? = '' OR account = ?)
                       AND (? = '' OR sender LIKE ? ESCAPE '\\' OR text LIKE ? ESCAPE '\\')"""
            params = (account, account, query, f"%{_like(query)}%", f"%{_like(query)}%")
            total = connection.execute("SELECT COUNT(*) FROM messages " + where, params).fetchone()[0]
            page = min(page, max(1, (total + page_size - 1) // page_size))
            rows = connection.execute(
                "SELECT account_index, account, sender, text, received_at FROM messages "
                + where + " ORDER BY received_at DESC, rowid DESC LIMIT ? OFFSET ?",
                (*params, page_size, (page - 1) * page_size),
            ).fetchall()
        finally:
            connection.close()
        return [
            {
                "account_index": row[0],
                "account": row[1],
                "sender": row[2],
                "text": row[3],
                "received_at": row[4],
            }
            for row in rows
        ], total, page

    def _account_live_status(self, account: dict) -> str:
        state = self._runtime_account(account)
        labels = {
            "online": "语音已连接", "connecting": "语音正在连接",
            "reconnecting": "语音正在重新连接", "failed": "语音连接失败", "offline": "语音未连接",
            "paused": "手机接管中" if state.get("error_code") == "local_ownership" else "接听已暂停",
        }
        label = labels.get(state.get("state"), "未连接")
        tone = "" if state.get("state") == "online" else " warning" if state.get("state") == "failed" else " neutral"
        tags = [f'<span class="tag{tone}">{label}</span>']
        route_label = {"ios": "iOS Rindt", "telegram": "Telegram", "none": "不转接"}[effective_incoming_route(self.config, account)]
        tags.append(f'<span class="tag neutral">来电：{route_label}</span>')
        expired = state.get("auth_expired") is True
        complete = _account_has_credentials(account)
        if expired:
            tags.append('<span class="tag warning">登录已失效</span>')
        elif complete:
            tags.append('<span class="tag">凭据完整</span>')
        else:
            tags.append('<span class="tag warning">凭据不完整</span>')
        hint = connection_hint(state)
        content = f'<div class="tags">{"".join(tags)}</div>'
        if hint and not expired:
            content += f'<p class="status-hint">{_h(hint)}</p>'
        if effective_incoming_route(self.config, account) == "telegram" and self.telegram_state in {"login_required", "failed"}:
            action = "需要登录" if self.telegram_state == "login_required" else "连接失败"
            content += f'<p class="status-hint">Telegram {action}，<a href="/providers/telegram-user">前往处理</a></p>'
        if expired or not complete:
            content += '<details class="account-renew"><summary>在 Rindt 重新登录</summary>'
            content += '<p>在 Rindt 重新登录此号码，再同步到 Jochen；也可<a href="#account-import">导入更新后的凭据</a>。</p></details>'
        if state.get("state") == "paused":
            content += '<button class="secondary" name="action" value="resume" data-account-resume formnovalidate>恢复服务器接听</button>'
            content += '<div data-resume-confirm hidden><div class="inline-action"><span class="status-hint">确认手机已结束通话</span>'
            content += '<button name="confirm" value="resume" data-resume-confirm-submit formnovalidate>确认恢复</button>'
            content += '<button type="button" class="secondary" data-resume-cancel>取消</button></div></div>'
        return content

    def _accounts_view(self, csrf: str, accounts: list[dict], error: str, *, notice: str = "") -> str:
        cards = []
        for index, account in enumerate(accounts):
            number = _account_number(account)
            label = str(account.get("label", ""))
            avatar = _account_avatar(account)
            hosting = "已开启托管" if str(account.get("cs_forward", "")) == "2" else "未开启托管"
            account_key = _account_key(account)
            delete_query = urlencode({"index": index, "account_key": account_key})
            route_options = "".join(f'<option value="{value}"{" selected" if account.get("incoming_route", "default") == value else ""}>{label}</option>' for value, label in (("default", "沿用默认"), ("ios", "iOS Rindt"), ("telegram", "Telegram"), ("none", "不转接")))
            cards.append(
                f"""<form method="post" action="/accounts/update" class="account-card" data-account-form>
                <input type="hidden" name="csrf" value="{_h(csrf)}">
                <input type="hidden" name="index" value="{index}">
                <input type="hidden" name="account_key" value="{_h(account_key)}">
                <div class="account-head"><div class="account-identity">{avatar}<div>
                <p class="account-number">{_h(number)}</p>
                <span class="tag" title="托管状态来自上次账户同步">{hosting}</span>
                </div></div><span class="index">#{index + 1}</span></div>
                <div data-live-account="{_h(account_key)}">{self._account_live_status(account)}</div>
                <label>来电接听方式<select name="incoming_route">{route_options}</select></label>
                <div class="account-edit"><input name="label" value="{_h(label)}" aria-label="账户名称" placeholder="账户名称（可选）">
                <button name="action" value="update">保存</button>
                <a class="button danger" href="/accounts/delete?{_h(delete_query)}">删除</a></div>
                <span class="inline-feedback" data-inline-result role="status" hidden></span></form>"""
            )
        account_list = "".join(cards) or '<p class="empty">暂无账户。可在 Rindt 中连接此服务器并上传账户，或在下方导入。</p>'
        return f"""{self._navigation("accounts", csrf)}{_error(error)}{_notice(notice)}
        <section class="page-intro"><h1>账户管理</h1><p>共 {len(accounts)} 个账户</p></section>
        <p class="inline-feedback" data-live-status-feedback role="status" hidden></p>
        <p class="muted" data-live-account-changes hidden>账户列表已更新。<a href="/accounts">重新打开账户页</a>可查看更改。</p>
        <section class="account-list" data-live-accounts>{account_list}</section>
        <section class="card account-import" id="account-import"><h2>导入 Rindt 账户</h2>
        <p class="muted">从 Rindt 导出账户 JSON，在此选择文件或粘贴。</p>
        <form method="post" action="/accounts/import" enctype="multipart/form-data" class="import-form">
          <input type="hidden" name="csrf" value="{_h(csrf)}">
          <label class="file-picker"><span>选择 JSON 文件（最大 512 KB）</span><input type="file" name="account_file" accept="application/json,.json"></label>
          <label>或粘贴 JSON<textarea name="account_json" rows="6" placeholder="粘贴 Rindt 导出的 JSON"></textarea></label>
          <label>导入方式<select name="mode"><option value="merge">合并并更新</option><option value="replace">替换全部账户</option></select></label>
          <button type="submit">导入账户</button>
        </form></section>"""

    def _messages_view(
        self,
        csrf: str,
        accounts: list[dict],
        messages: list[dict],
        selected_account: str,
        query: str,
        error: str,
        page: int,
        page_size: int,
        total: int,
    ) -> str:
        options = ['<option value="">全部账户</option>']
        for index, account in enumerate(accounts):
            number = _account_key(account)
            selected = " selected" if selected_account == number else ""
            options.append(
                f'<option value="{_h(number)}"{selected}>#{index + 1} {_h(_account_number(account))}</option>'
            )
        sizes = "".join(f'<option value="{size}"{" selected" if size == page_size else ""}>{size} 条</option>' for size in (10, 20))
        results = self._message_results(messages, selected_account, query, page, page_size, total)
        return f"""{self._navigation("messages", csrf)}
        <section class="page-intro"><h1>短信</h1></section>
        <form method="get" action="/messages" class="card filters" data-message-filters>
          <label>账户<select name="account">{''.join(options)}</select></label>
          {_field("搜索发送者或内容", "q", query, placeholder="输入关键词")}
          <label>每页显示<select name="page_size">{sizes}</select></label>
          <button type="submit">筛选</button>
        </form><p class="error" data-message-error role="alert"{"" if error else " hidden"}>{_h(error)}</p>
        <div data-message-results>{results}</div>"""

    def _message_results(self, messages: list[dict], account: str, query: str, page: int, page_size: int, total: int) -> str:
        items = []
        for message in messages:
            account_name = str(message["account"])
            items.append(
                f"""<article class="message-card"><div class="message-meta">
                <span>{_h(message['sender'] or '未知号码')}</span><span>账户：{_h(account_name)}</span>
                <time>{_h(message['received_at'])}</time></div>
                <p>{_h(message['text'])}</p></article>"""
            )
        message_list = "".join(items) or '<p class="empty">没有符合条件的短信</p>'
        pages = max(1, (total + page_size - 1) // page_size)
        def link(target: int, label: str) -> str:
            if target < 1 or target > pages:
                return f'<span class="button quiet disabled" aria-disabled="true">{label}</span>'
            url = "/messages?" + urlencode({"account": account, "q": query, "page_size": page_size, "page": target})
            return f'<a class="button quiet" data-page-link href="{_h(url)}">{label}</a>'
        return f"""<section class="message-list">{message_list}</section>
        <nav class="message-pagination" aria-label="短信分页">{link(page - 1, "上一页")}
          <span role="status">第 {page} / {pages} 页，共 {total} 条</span>{link(page + 1, "下一页")}</nav>"""

    def _telegram_user_view(
        self,
        csrf: str,
        login: TelegramLogin | None,
        message: str,
        *,
        error: bool = False,
    ) -> str:
        status = "已保存登录会话" if self._telegram_session_saved() else "尚未登录"
        feedback = _error(message) if error else _notice(message)
        if login is None:
            form = f"""<form method="post" action="/providers/telegram-user/send-code" class="provider-login">
              <input type="hidden" name="csrf" value="{_h(csrf)}">
              {_field("电话号码", "phone", "", "tel", placeholder="+8613800000000", required=True)}
              <button type="submit">发送验证码</button></form>"""
        elif login.needs_password:
            form = f"""<form method="post" action="/providers/telegram-user/verify" class="provider-login">
              <input type="hidden" name="csrf" value="{_h(csrf)}">
              {_field("两步验证密码", "password", "", "password", required=True)}
              <button type="submit">完成登录</button></form>"""
        else:
            form = f"""<form method="post" action="/providers/telegram-user/verify" class="provider-login">
              <input type="hidden" name="csrf" value="{_h(csrf)}">
              {_field("Telegram 验证码", "code", "", "text", placeholder="12345", required=True)}
              <button type="submit">验证并登录</button></form>"""
        return f"""{self._navigation("settings", csrf)}
        <section class="page-intro"><h1>Telegram 用户登录</h1></section>
        {feedback}<section class="card"><p class="provider-status">登录会话：{status}</p>
        <form method="post" action="/providers/telegram-user/retry" data-telegram-retry-form>
          <input type="hidden" name="csrf" value="{_h(csrf)}"><div data-live-telegram>{self._telegram_runtime_html()}</div>
          <span class="inline-feedback" data-live-status-feedback role="status" hidden></span>
          <span class="inline-feedback" data-telegram-result role="status" hidden></span></form>
        <p class="muted">登录前请先在设置中保存 API ID 和 API Hash。</p>
        {form}</section>"""

    def _telegram_session_saved(self) -> bool:
        session = pathlib.Path(f"{self.config.session}.session")
        if not session.is_file():
            return False
        try:
            connection = sqlite3.connect(f"{session.resolve().as_uri()}?mode=ro", uri=True)
            try:
                row = connection.execute("SELECT auth_key FROM sessions LIMIT 1").fetchone()
                return bool(row and row[0])
            finally:
                connection.close()
        except sqlite3.Error:
            return False

    def _navigation(self, active: str, csrf: str) -> str:
        links = []
        for key, href, label in (
            ("settings", "/", "设置"),
            ("accounts", "/accounts", "账户"),
            ("messages", "/messages", "短信"),
            ("mobile", "/mobile", "iOS 接入"),
            ("help", "/help", "使用帮助"),
        ):
            current = ' class="active"' if key == active else ""
            links.append(f'<a href="{href}"{current}>{label}</a>')
        return f"""<header><a class="brand" href="/">JC</a><nav>{''.join(links)}</nav>
        <form method="post" action="/logout"><input type="hidden" name="csrf" value="{_h(csrf)}">
        <button class="quiet">退出</button></form></header>"""

    def _bark_candidate(self, form) -> BarkConfig:
        return BarkConfig(
            server_url=str(form.get("bark_server_url", self.config.bark.server_url)).strip(),
            device_key=str(form.get("bark_device_key", "")).strip() or self.config.bark.device_key,
            group=str(form.get("bark_group", self.config.bark.group)).strip(),
            sound=str(form.get("bark_sound", self.config.bark.sound)).strip(),
            level=str(form.get("bark_level", self.config.bark.level)).strip(),
            continuous_call="bark_continuous_call" in form,
        )

    def _candidate(self, form) -> Config:
        def integer(name: str) -> int:
            try:
                return int(str(form.get(name, "")).strip())
            except ValueError as error:
                labels = {
                    "api_id": "API ID",
                    "target_user_id": "通话目标用户 ID",
                    "record_after_seconds": "无人接听等待秒数",
                }
                raise ValueError(f"{labels.get(name, name)}必须是数字") from error

        allowed_text = str(form.get("allowed_user_ids", ""))
        try:
            allowed = tuple(
                dict.fromkeys(
                    int(value)
                    for value in re.split(r"[\s,]+", allowed_text.strip())
                    if value
                )
            )
        except ValueError as error:
            raise ValueError("允许使用机器人的用户 ID 必须是逗号分隔的数字") from error
        target = integer("target_user_id")
        if not allowed and target > 0:
            allowed = (target,)
        new_password = str(form.get("new_password", ""))
        confirm_password = str(form.get("confirm_password", ""))
        password = self.config.web.password
        if new_password or confirm_password:
            if new_password != confirm_password:
                raise ValueError("new passwords do not match")
            if len(new_password) < 10:
                raise ValueError("new password must contain at least 10 characters")
            password = new_password
        api_key = str(form.get("api_key", "")).strip() or self.config.api_key
        bot_token = str(form.get("bot_token", "")).strip() or self.config.bot_token
        call_route = form.get("call_route")
        if call_route is not None and call_route not in {"none", "telegram", "ios"}:
            raise ValueError("请选择有效的来电接听方式")
        call_telegram = call_route == "telegram" if call_route is not None else "call_telegram_user" in form
        call_ios = call_route == "ios" if call_route is not None else "call_ios" in form
        return dataclasses.replace(
            self.config,
            api_key=api_key,
            api_id=integer("api_id"),
            bot_token=bot_token,
            target_user_id=target,
            allowed_user_ids=allowed,
            web=dataclasses.replace(self.config.web, password=password),
            bark=self._bark_candidate(form),
            notifications=NotificationRules(
                message_telegram_bot="message_telegram_bot" in form,
                message_telegram_user="message_telegram_user" in form,
                message_bark="message_bark" in form,
                call_telegram_user=call_telegram,
                call_ios=call_ios,
                call_bark="call_bark" in form,
                record_unanswered="record_unanswered" in form,
                record_after_seconds=integer("record_after_seconds"),
            ),
        )

    def _login_form(self, error: str) -> str:
        return f"""<section class="card login"><div class="mark">JC</div>
        <h1>欢迎使用 Jochen</h1>
        {_error(error)}
        <form method="post" action="/login">
          <label>密码<input name="password" type="password" autocomplete="current-password" enterkeyhint="go" autofocus required></label>
          <button type="submit">登录</button>
        </form></section>"""

    def _configuration_form(self, csrf: str, error: str, *, form=None, notice: str = "") -> str:
        config = self.config
        def field(label, name, value, kind="text", **options):
            if form is not None and name in form:
                value = str(form[name])
            return _field(label, name, value, kind, **options)

        def checked(name, saved):
            return " checked" if (name in form if form is not None else saved) else ""

        allowed = ", ".join(str(value) for value in config.allowed_user_ids)
        rules = config.notifications
        message_bot = checked("message_telegram_bot", rules.message_telegram_bot)
        message_user = checked("message_telegram_user", rules.message_telegram_user)
        message_bark = checked("message_bark", rules.message_bark)
        call_route = "ios" if rules.call_ios else "telegram" if rules.call_telegram_user else "none"
        if form is not None:
            call_route = str(form.get("call_route", "ios" if "call_ios" in form else "telegram" if "call_telegram_user" in form else "none"))
        call_options = "".join(
            f'<label><input name="call_route" type="radio" value="{value}"{" checked" if call_route == value else ""}>{label}</label>'
            for value, label in (("none", "不转接来电"), ("telegram", "Telegram 接听"), ("ios", "iOS Rindt 接听"))
        )
        call_bark = checked("call_bark", rules.call_bark)
        record_unanswered = checked("record_unanswered", rules.record_unanswered)
        bark_continuous = checked("bark_continuous_call", config.bark.continuous_call)
        telegram_status = "已登录" if self._telegram_session_saved() else "尚未登录"
        bark_level = str(form.get("bark_level", config.bark.level)) if form is not None else config.bark.level
        record_seconds = str(form.get("record_after_seconds", rules.record_after_seconds)) if form is not None else str(rules.record_after_seconds)
        bark_levels = "".join(
            f'<option value="{value}"{" selected" if bark_level == value else ""}>{label}</option>'
            for value, label in (
                ("active", "普通"),
                ("timeSensitive", "时效性"),
                ("passive", "静默"),
                ("critical", "重要警告"),
            )
        )
        return f"""{self._navigation("settings", csrf)}{_error(error)}{_notice(notice)}
        <section class="page-intro"><h1>设置</h1></section>
        <form method="post" action="/save" class="settings">
          <input type="hidden" name="csrf" value="{_h(csrf)}">
          <section class="card"><h2>通知规则</h2>
            <div class="rule-list">
              <div class="rule-row"><span>收到短信时通知</span><div class="rule-options">
                <label><input name="message_telegram_bot" type="checkbox"{message_bot}>Telegram 机器人</label>
                <label><input name="message_telegram_user" type="checkbox"{message_user}>Telegram 用户</label>
                <label><input name="message_bark" type="checkbox"{message_bark}>Bark</label>
              </div></div>
              <div class="rule-row"><span>默认来电接听方式</span><div class="rule-options">{call_options}</div></div>
              <div class="rule-row"><span>收到来电时通知</span><div class="rule-options">
                <label><input name="call_bark" type="checkbox"{call_bark}>Bark</label>
              </div></div>
              <div class="record-rule"><label class="inline-check"><input name="record_unanswered" type="checkbox"{record_unanswered}>Telegram 通话无人接听</label>
                <label class="seconds"><input name="record_after_seconds" type="number" min="1" value="{_h(record_seconds)}" required><span>秒后启用语音录制</span></label>
              </div>
            </div>
            <p class="muted">各号码可在账户页单独设置，不影响 Rindt 主动拨号。使用 Rindt 前，请在<a href="/mobile">iOS 接入</a>启用服务器并关联设备。</p>
          </section>
          <section class="card provider-card"><div class="provider-head"><h2>Telegram 机器人</h2></div>
            <div class="grid">
              {field("机器人令牌", "bot_token", "", "password", placeholder="留空保留当前令牌", wide=True)}
              {field("允许使用机器人的用户 ID", "allowed_user_ids", allowed, placeholder="123456789, 987654321", wide=True)}
            </div>
          </section>
          <section class="card provider-card"><div class="provider-head"><h2>Telegram 用户</h2><span class="tag">{telegram_status}</span></div>
            <div data-live-telegram>{self._telegram_runtime_html()}</div><span class="inline-feedback" data-telegram-result role="status" hidden></span>
            <span class="inline-feedback" data-live-status-feedback role="status" hidden></span>
            <div class="grid">
              {field("API ID", "api_id", str(config.api_id), "number", required=True)}
              {field("API Hash", "api_key", config.api_key, placeholder="Telegram API Hash")}
              {field("目标用户 ID", "target_user_id", str(config.target_user_id), "number", required=True, wide=True)}
            </div>
            <a class="button secondary top-gap" href="/providers/telegram-user">登录 Telegram 用户</a>
          </section>
          <section class="card provider-card"><div class="provider-head"><h2>Bark</h2></div>
            <div class="grid">
              {field("服务器地址", "bark_server_url", config.bark.server_url, placeholder="https://api.day.app", wide=True)}
              {field("设备密钥", "bark_device_key", "", "password", placeholder="留空保留当前设备密钥", wide=True)}
              {field("通知分组", "bark_group", config.bark.group, placeholder="Jochen")}
              {field("提示音", "bark_sound", config.bark.sound, placeholder="留空使用默认提示音")}
              <label>通知级别<select name="bark_level">{bark_levels}</select></label>
              <div class="check-stack">
                <label class="check"><input name="bark_continuous_call" type="checkbox"{bark_continuous}><span>来电持续响铃 30 秒</span></label>
              </div>
            </div>
            <div class="inline-action top-gap">
              <button class="secondary" type="submit" formaction="/notifications/bark/test" formnovalidate data-bark-test>发送测试通知</button>
              <span class="inline-feedback" data-bark-result role="status" hidden></span>
            </div>
          </section>
          <section class="card"><h2>网页密码</h2>
            <div class="grid">
              {field("新密码", "new_password", "", "password", placeholder="留空保留当前密码")}
              {field("确认新密码", "confirm_password", "", "password", placeholder="再次输入新密码")}
            </div>
          </section>
          <div class="actions"><p>保存后会自动重新载入通话和通知服务。</p><button type="submit">保存设置</button></div>
        </form>"""

    def _page(self, title: str, body: str, status: int = 200) -> web.Response:
        document = f"""<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1"><title>{_h(title)} - Jochen</title>
        <link rel="icon" href="/favicon.svg" type="image/svg+xml" sizes="any">
        <script defer src="/assets/admin.js"></script>
        <style>{_CSS}</style></head><body><main>{body}
        <footer class="site-footer">Jochen {_h(__version__)}</footer></main></body></html>"""
        return web.Response(text=document, content_type="text/html", status=status)


def _wants_json(request: web.Request) -> bool:
    return "application/json" in request.headers.get("Accept", "")


def _field(
    label: str,
    name: str,
    value: str,
    kind: str = "text",
    *,
    placeholder: str = "",
    required: bool = False,
    wide: bool = False,
) -> str:
    classes = ' class="wide"' if wide else ""
    requirement = " required" if required else ""
    return (
        f"<label{classes}>{_h(label)}<input name=\"{_h(name)}\" type=\"{_h(kind)}\" "
        f'value="{_h(value)}" placeholder="{_h(placeholder)}"{requirement}></label>'
    )


def _account_number(account: dict) -> str:
    mobile = re.sub(r"\D", "", str(account.get("mobile", "")))
    if not mobile:
        value = re.sub(
            r"\D", "", str(account.get("e164") or account.get("user_id") or "")
        )
        country = re.sub(r"\D", "", str(account.get("country_code", "")))
        mobile = value[len(country) :] if country and value.startswith(country) else value
    if len(mobile) == 11:
        return f"{mobile[:3]} {mobile[3:7]} {mobile[7:]}"
    if len(mobile) == 8:
        return f"{mobile[:4]} {mobile[4:]}"
    return mobile


def _account_avatar(account: dict) -> str:
    value = str(account.get("avatar_url") or account.get("icon") or "").strip()
    try:
        parsed = urlsplit(value)
    except ValueError:
        parsed = None
    if parsed is not None and parsed.scheme == "https" and parsed.netloc:
        return (
            f'<img class="account-avatar" src="{_h(value)}" alt="" '
            'loading="lazy" referrerpolicy="no-referrer">'
        )
    return '<span class="account-avatar account-avatar-fallback" aria-hidden="true">JC</span>'


def _account_has_credentials(account: dict) -> bool:
    # The monitor fetches phone_login_token from http_token before connecting.
    # A mobile upload need not contain this cached, short-lived Router token.
    return bool(
        str(account.get("http_token", "")).strip()
        and (
            str(account.get("sip_password", "")).strip()
            or str(account.get("sip_password_enc", "")).strip()
        )
    )


def _like(value: str) -> str:
    return value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def _localized_error(error: object) -> str:
    message = str(error)
    translations = {
        "telegram api_key, api_id, and bot_token are required": "请填写 Telegram API ID、API Hash 和机器人令牌",
        "telegram target_user_id must be a positive user ID": "Telegram 通话目标用户 ID 必须是正数",
        "telegram allowed_user_ids must contain positive user IDs": "允许使用机器人的用户 ID 必须是正数",
        "jochen record_after_seconds must be positive": "无人接听等待秒数必须大于 0",
        "web host is required": "网页监听地址不能为空",
        "web port must be between 1 and 65535": "网页端口必须在 1 到 65535 之间",
        "web password must contain at least 10 characters": "网页密码至少需要 10 个字符",
        "new passwords do not match": "两次输入的新密码不一致",
        "new password must contain at least 10 characters": "新密码至少需要 10 个字符",
        "bark device_key is required": "请填写 Bark 设备密钥",
        "bark server_url must use http or https": "Bark 服务器地址必须使用 http 或 https",
        "bark level is invalid": "Bark 通知级别无效",
        "bark must enable at least one event type": "请至少选择一种 Bark 通知事件",
        "Bark rejected the notification": "Bark 拒绝了测试通知",
        "Bark connection failed": "无法连接 Bark 服务器",
        "mobile backend requires web.enabled": "启用 iOS 接入需要开启网页服务",
        "mobile api_token must contain at least 24 characters": "设备接入令牌至少需要 24 个字符，留空可自动生成",
        "apns certificate file not found": "缺少推送证书，请安装包含证书的完整 Jochen 发布包",
        "apns certificate is expired or not yet valid": "推送证书已过期或尚未生效，请更新证书后重试",
        "apns certificate does not match bundle_id": "推送证书与填写的 Bundle ID 不匹配",
        "apns certificate and private key do not match": "推送证书与私钥不匹配，请重新安装完整证书",
        "Telegram calls and iOS Rindt calls are mutually exclusive": "Telegram 与 iOS Rindt 来电接听只能选择一个",
        "iOS Rindt calls require the mobile backend": "请先启用 iOS 接入；关闭接入前请将来电接听方式改为不转接或 Telegram",
    }
    if message in translations:
        return translations[message]
    if message.startswith("apns ") or message.startswith("APNs "):
        return "APNs 服务端配置尚未就绪，请联系服务器管理员"
    path_messages = {
        "accounts export not found:": "找不到账户文件：",
        "monitor binary not found:": "找不到监听程序：",
        "Router CA not found:": "找不到 Router CA：",
    }
    for prefix, translated in path_messages.items():
        if message.startswith(prefix):
            return translated + message[len(prefix) :].strip()
    return message


def _error(message: str) -> str:
    return f'<p class="error" role="alert">{_h(message)}</p>' if message else ""


def _notice(message: str) -> str:
    return f'<p class="notice" role="status">{_h(message)}</p>' if message else ""


def _h(value: object) -> str:
    return html.escape(str(value), quote=True)


_CSS = """
:root{color-scheme:light;--ink:#16221d;--muted:#607068;--line:#dce6df;--paper:#fff;--accent:#137a4b;--soft:#edf7f1;--danger:#a62929}
*{box-sizing:border-box;font-weight:400!important}
body{margin:0;background:#f4f7f5;color:var(--ink);font:15px/1.5 ui-sans-serif,system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
main{width:min(920px,calc(100% - 32px));margin:32px auto 80px}
.site-footer{margin-top:32px;text-align:center;color:var(--muted);font-size:13px}
header{display:flex;align-items:center;gap:20px;margin-bottom:34px}.brand{width:42px;height:42px;border-radius:12px;display:grid;place-items:center;background:var(--accent);color:#fff;text-decoration:none}nav{display:flex;gap:6px;flex:1}nav a{color:var(--muted);padding:8px 13px;border-radius:9px;text-decoration:none}nav a.active{background:var(--soft);color:var(--accent)}
h1{font-size:clamp(30px,5vw,44px);line-height:1.08;letter-spacing:-.035em;margin:4px 0}h2{font-size:20px;margin:0 0 18px}.page-intro{margin-bottom:24px}.page-intro p{color:var(--muted);margin:8px 0}.eyebrow{letter-spacing:.12em;font-size:12px;color:var(--accent);margin:0}.muted,.actions p{color:var(--muted)}
.card{background:var(--paper);border:1px solid var(--line);border-radius:18px;padding:26px;box-shadow:0 10px 35px rgba(29,65,46,.06)}.settings,.message-list{display:grid;gap:18px}.account-list{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px}.account-import{margin-top:18px}.grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:18px}.wide{grid-column:1/-1}
.guide li{margin:10px 0}.guide a,.muted a{color:var(--accent)}.guide pre{overflow:auto;padding:16px;background:#f4f7f5;border:1px solid var(--line);border-radius:8px;line-height:1.6}.guide code{font:13px/1.6 ui-monospace,SFMono-Regular,Menlo,monospace}.table-scroll{overflow:auto;max-width:100%;min-width:0}table{width:100%;border-collapse:collapse;text-align:left}td,th{border-bottom:1px solid var(--line);padding:12px 8px;vertical-align:top}th{color:var(--muted)}
label{display:grid;gap:7px}input,textarea,select{width:100%;border:1px solid #bdccc3;border-radius:10px;padding:11px 12px;background:#fbfdfc;color:var(--ink);font:inherit;outline:none}textarea{resize:vertical;min-height:120px}input:focus,textarea:focus,select:focus{border-color:var(--accent);box-shadow:0 0 0 3px rgba(19,122,75,.12)}
button,.button{border:0;border-radius:10px;background:var(--accent);color:#fff;padding:11px 18px;font:inherit;cursor:pointer;text-decoration:none;display:inline-block}.quiet{background:transparent;color:var(--muted);border:1px solid var(--line)}.secondary{background:var(--soft);color:var(--accent)}.top-gap{margin-top:18px}.danger{background:#fff;color:var(--danger);border:1px solid #eccaca}
.actions{display:flex;align-items:center;justify-content:space-between;gap:20px}.actions p{margin:0;max-width:550px}.login{max-width:440px;margin:12vh auto}.login form,.import-form,.provider-login{display:grid;gap:18px;margin-top:24px}.file-picker{position:relative;border:1px dashed #9fb4a7;border-radius:10px;padding:14px;text-align:center;color:var(--accent);cursor:pointer}.file-picker input{position:absolute;inset:0;opacity:0;cursor:pointer}.mark{width:48px;height:48px;border-radius:14px;display:grid;place-items:center;background:var(--accent);color:white;margin-bottom:24px}
.error,.notice{border-radius:10px;padding:10px 12px}.error{background:#fff0f0;color:var(--danger);border:1px solid #f1cccc}.notice{background:var(--soft);color:var(--accent);border:1px solid #cce6d5}.check{grid-column:1/-1;display:flex;align-items:center;padding:13px;border:1px solid var(--line);border-radius:10px}.check input,.inline-check input,.rule-options input{width:18px;height:18px;margin:0 10px 0 0}.check span{display:grid}.check-stack{display:grid;gap:8px}.check-stack .check{grid-column:auto}.check small{color:var(--muted)}
.rule-list{display:grid;gap:0;border:1px solid var(--line);border-radius:12px;overflow:hidden}.rule-row,.record-rule{display:grid;grid-template-columns:190px 1fr;gap:18px;align-items:center;padding:16px}.rule-row+.rule-row,.record-rule{border-top:1px solid var(--line)}.rule-options{display:flex;flex-wrap:wrap;gap:10px 20px}.rule-options label,.inline-check{display:flex;align-items:center}.record-rule{grid-template-columns:1fr auto}.seconds{display:flex;align-items:center;gap:8px}.seconds input{width:84px}.provider-head{display:flex;justify-content:space-between;gap:20px;align-items:start;margin-bottom:18px}.provider-head h2,.provider-head p{margin-top:0}.provider-head h2{margin-bottom:6px}.provider-head p{margin-bottom:0}.provider-status{margin-top:0}
.centered{text-align:center;max-width:560px;margin:15vh auto}.centered .button{margin-top:12px}.success{color:var(--accent);letter-spacing:.12em;font-size:12px}.account-card{background:var(--paper);border:1px solid var(--line);border-radius:14px;padding:15px;display:grid;gap:13px}.account-head{display:flex;justify-content:space-between;align-items:start;gap:12px}.account-identity{display:flex;align-items:center;gap:11px;min-width:0}.account-avatar{width:42px;height:42px;border-radius:50%;object-fit:cover;flex:0 0 auto;background:var(--soft);border:1px solid var(--line)}.account-avatar-fallback{display:grid;place-items:center;color:var(--accent);font-size:12px}.account-number{font-size:17px;line-height:1.2;margin:0 0 5px;white-space:nowrap}.index{color:var(--muted);font-size:12px}.tags{display:flex;flex-wrap:wrap;gap:5px}.tag{background:var(--soft);color:var(--accent);border-radius:999px;padding:2px 7px;font-size:11px}.tag.neutral{background:#eff2f0;color:var(--muted)}.tag.warning{background:#fff2df;color:#8c5818}.account-edit{display:grid;grid-template-columns:minmax(0,1fr) auto auto;gap:7px}.status-hint{font-size:12px;color:var(--muted);margin:6px 0 0}.account-renew{font-size:13px;margin-top:7px}.account-renew summary{cursor:pointer;color:var(--accent)}.account-renew p{margin:7px 0 0;color:var(--muted)}.account-renew a{color:var(--accent)}.account-edit input{min-width:0;padding:8px 10px}.account-edit button,.account-edit .button{padding:8px 11px}.confirm-card{max-width:520px;margin:10vh auto}.confirm-account{font-size:20px;margin:20px 0 4px}.confirm-actions{display:flex;justify-content:flex-end;align-items:center;gap:10px;margin-top:24px}.confirm-actions form{margin:0}.filters{display:grid;grid-template-columns:220px 1fr auto;align-items:end;gap:14px;margin-bottom:18px}.message-card{background:var(--paper);border:1px solid var(--line);border-radius:14px;padding:18px 20px}.message-meta{display:flex;flex-wrap:wrap;gap:8px 18px;color:var(--muted);font-size:13px}.message-card p{margin:12px 0 0;white-space:pre-wrap;overflow-wrap:anywhere}.empty{border:1px dashed #bdccc3;border-radius:14px;padding:30px;text-align:center;color:var(--muted)}
/* Allow grid and flex content to shrink without hiding long messages. */
.card,.account-card,.message-card,.grid>*,.filters>*,.provider-head>*,.account-identity>div{min-width:0}
input,textarea,select{min-width:0;max-width:100%}
.message-meta,.error,.notice,.guide,.site-footer{overflow-wrap:anywhere}
.message-meta>*{min-width:0;max-width:100%}
.check input,.inline-check input,.rule-options input{flex-shrink:0}
.filters{grid-template-columns:180px minmax(0,1fr)110px auto}
.message-pagination{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;margin-top:20px;font-size:14px;color:var(--muted)}
.message-pagination .disabled{opacity:.45;cursor:default}.inline-action{display:flex;align-items:center;gap:12px;flex-wrap:wrap}.inline-feedback{font-size:13px;color:var(--accent)}.inline-feedback.is-error{color:var(--danger)}
[data-message-results][aria-busy=true]{opacity:.6}
@media(prefers-reduced-motion:no-preference){[data-message-results]{transition:opacity 150ms ease}}
@media(hover:hover){button:not(:disabled):hover,.button:hover{box-shadow:0 0 0 2px rgba(19,122,75,.12)}nav a:hover{background:var(--soft);color:var(--accent)}}
button:not(:disabled):active,.button:active{box-shadow:inset 0 0 0 100px rgba(0,0,0,.06)}
@keyframes content-appear{from{opacity:.8}to{opacity:1}}
@media(prefers-reduced-motion:no-preference){main{animation:content-appear 160ms ease-out}button,.button,nav a{transition:background-color 150ms ease,color 150ms ease,border-color 150ms ease,box-shadow 150ms ease}input,textarea,select{transition:border-color 150ms ease,box-shadow 150ms ease}}
@media(max-width:720px){input,textarea,select{font-size:16px}main{margin-top:20px}header{gap:10px;align-items:center;flex-wrap:wrap}nav{gap:0;flex-wrap:wrap}nav a{padding:7px 9px}.grid,.filters,.rule-row,.record-rule,.account-list{grid-template-columns:1fr}.wide{grid-column:auto}.actions{align-items:stretch;flex-direction:column}.actions button{width:100%}.card{padding:20px}.account-edit{grid-template-columns:minmax(0,1fr) auto auto}.provider-head{align-items:center}}
@media(max-width:400px){.account-edit{grid-template-columns:1fr 1fr}.account-edit input{grid-column:1/-1}.account-edit .button{text-align:center}}
@media(max-width:720px){.device-table thead{display:none}.device-table,.device-table tbody,.device-table tr{display:block;width:100%}.device-table tr{padding:8px 0;border-bottom:1px solid var(--line)}.device-table tr:last-child{border-bottom:0}.device-table td{display:grid;grid-template-columns:5em minmax(0,1fr);gap:12px;border:0;padding:8px 0}.device-table td::before{content:attr(data-label);color:var(--muted)}.device-table td>div{min-width:0;overflow-wrap:anywhere}}
"""

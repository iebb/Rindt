from __future__ import annotations

import asyncio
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
import tempfile
import time
from collections.abc import Awaitable, Callable

from aiohttp import web

from .config import Config, WebConfig, save_config, validate_runtime


log = logging.getLogger(__name__)

COOKIE_NAME = "justcall_admin"
SESSION_SECONDS = 12 * 60 * 60
MAX_ACCOUNT_IMPORT_BYTES = 512 * 1024


def _set_security_headers(response: web.StreamResponse) -> None:
    response.headers["Cache-Control"] = "no-store"
    response.headers["Content-Security-Policy"] = (
        "default-src 'none'; style-src 'unsafe-inline'; "
        "form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
    )
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"


def load_account_document(path: pathlib.Path) -> tuple[dict, list[dict]]:
    try:
        parsed = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ValueError("无法读取账户文件") from error
    return load_account_document_from_value(parsed)


def load_account_document_from_value(parsed: object) -> tuple[dict, list[dict]]:
    if isinstance(parsed, list):
        document = {"app": "rinkx", "accounts": parsed}
    elif isinstance(parsed, dict) and isinstance(parsed.get("accounts"), list):
        document = parsed
    else:
        raise ValueError("账户文件必须包含 accounts 数组")
    accounts = document["accounts"]
    if not accounts or any(not isinstance(account, dict) for account in accounts):
        raise ValueError("账户文件中没有有效账户")
    for account in accounts:
        if not str(account.get("mobile", "")).strip():
            raise ValueError("每个账户都必须包含 mobile")
    return document, accounts


def _parse_account_import(raw: str) -> tuple[dict, list[dict]]:
    try:
        return load_account_document_from_value(json.loads(raw))
    except json.JSONDecodeError as error:
        raise ValueError("账户 JSON 格式无效") from error


def _account_key(account: dict) -> str:
    e164 = str(account.get("e164") or account.get("user_id") or "").strip()
    if e164:
        return e164
    country = str(account.get("country_code", "")).strip().lstrip("+")
    mobile = str(account.get("mobile", "")).strip()
    return f"+{country}{mobile}"


def _safe_accounts(path: pathlib.Path) -> list[dict]:
    try:
        return load_account_document(path)[1]
    except ValueError:
        return []


def save_account_document(path: pathlib.Path, document: dict) -> None:
    content = json.dumps(document, ensure_ascii=False, indent=2) + "\n"
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary_name = ""
    try:
        with tempfile.NamedTemporaryFile(
            "w", encoding="utf-8", dir=path.parent, delete=False
        ) as temporary:
            temporary_name = temporary.name
            os.chmod(temporary_name, 0o600)
            temporary.write(content)
            temporary.flush()
            os.fsync(temporary.fileno())
        os.replace(temporary_name, path)
    finally:
        if temporary_name:
            pathlib.Path(temporary_name).unlink(missing_ok=True)


class WebAdmin:
    def __init__(
        self, config: Config, on_saved: Callable[[], Awaitable[None] | None]
    ) -> None:
        self.config = config
        self.on_saved = on_saved
        self.sessions: dict[str, tuple[float, str]] = {}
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
                web.get("/accounts", self.accounts_page),
                web.post("/accounts/import", self.import_accounts),
                web.post("/accounts/update", self.update_account),
                web.get("/messages", self.messages_page),
                web.get("/login", self.login_page),
                web.post("/login", self.login),
                web.post("/save", self.save),
                web.post("/logout", self.logout),
                web.get("/healthz", self.health),
            ]
        )
        return app

    async def close(self) -> None:
        if self.runner is not None:
            await self.runner.cleanup()
            self.runner = None

    @web.middleware
    async def _headers(self, request: web.Request, handler):
        try:
            response = await handler(request)
        except web.HTTPException as error:
            _set_security_headers(error)
            raise
        _set_security_headers(response)
        return response

    async def health(self, _request: web.Request) -> web.Response:
        return web.json_response({"status": "ok"})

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
        token = secrets.token_urlsafe(32)
        csrf = secrets.token_urlsafe(24)
        self._prune_sessions()
        self.sessions[token] = (time.monotonic() + SESSION_SECONDS, csrf)
        response = web.Response(status=303, headers={"Location": "/"})
        response.set_cookie(
            COOKIE_NAME,
            token,
            max_age=SESSION_SECONDS,
            httponly=True,
            samesite="Strict",
            secure=request.secure,
        )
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
            _, accounts = load_account_document(self.config.accounts)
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
        self._check_csrf(form, session[1])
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
                    document, existing = load_account_document(self.config.accounts)
                except ValueError:
                    document, existing = {"app": "rinkx", "accounts": []}, []
                merged = {_account_key(account): account for account in existing}
                for account in incoming:
                    merged[_account_key(account)] = account
                document["accounts"] = list(merged.values())
            else:
                raise ValueError("导入模式无效")
            load_account_document_from_value(document)
            save_account_document(self.config.accounts, document)
        except (UnicodeDecodeError, ValueError, OSError) as error:
            return self._page(
                "账户管理",
                self._accounts_view(session[1], _safe_accounts(self.config.accounts), str(error)),
                status=400,
            )
        self._schedule_reload()
        return self._saved_page("账户已导入", "通话桥接正在重新载入账户。", "/accounts")

    async def update_account(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(form, session[1])
        try:
            document, accounts = load_account_document(self.config.accounts)
            index = int(str(form.get("index", "-1")))
            if index < 0 or index >= len(accounts):
                raise ValueError("账户不存在")
            action = str(form.get("action", "update"))
            if action == "delete":
                if len(accounts) == 1:
                    raise ValueError("至少需要保留一个账户")
                accounts.pop(index)
            elif action == "update":
                label = str(form.get("label", "")).strip()
                if len(label) > 100:
                    raise ValueError("账户名称不能超过 100 个字符")
                accounts[index]["label"] = label
            else:
                raise ValueError("账户操作无效")
            document["accounts"] = accounts
            save_account_document(self.config.accounts, document)
        except (TypeError, ValueError, OSError) as error:
            return self._page(
                "账户管理",
                self._accounts_view(session[1], _safe_accounts(self.config.accounts), str(error)),
                status=400,
            )
        self._schedule_reload()
        message = "账户已删除" if action == "delete" else "账户名称已保存"
        return self._saved_page(message, "通话桥接正在重新载入账户。", "/accounts")

    async def messages_page(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        account = request.query.get("account", "").strip()
        query = request.query.get("q", "").strip()[:200]
        try:
            messages = self._messages(account, query)
            accounts = _safe_accounts(self.config.accounts)
            error = ""
        except (OSError, sqlite3.Error) as load_error:
            messages, accounts = [], _safe_accounts(self.config.accounts)
            error = f"无法读取短信：{load_error}"
        return self._page(
            "短信", self._messages_view(session[1], accounts, messages, account, query, error)
        )

    async def save(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        self._check_csrf(form, session[1])
        try:
            candidate = self._candidate(form)
            validate_runtime(candidate)
            save_config(candidate)
        except (TypeError, ValueError, OSError) as error:
            return self._page(
                "设置",
                self._configuration_form(session[1], _localized_error(error)),
                status=400,
            )
        self.config = candidate
        self._schedule_reload()
        return self._saved_page("设置已保存", "通话桥接正在重新载入。", "/")

    async def logout(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is not None:
            form = await request.post()
            self._check_csrf(form, session[1])
            token = request.cookies.get(COOKIE_NAME, "")
            self.sessions.pop(token, None)
        response = web.Response(status=303, headers={"Location": "/login"})
        response.del_cookie(COOKIE_NAME)
        return response

    def _check_csrf(self, form, expected: str) -> None:
        if not secrets.compare_digest(str(form.get("csrf", "")), expected):
            raise web.HTTPForbidden(text="表单已失效，请刷新页面后重试。")

    def _schedule_reload(self) -> None:
        asyncio.get_running_loop().call_later(
            0.5, lambda: asyncio.create_task(self._notify_saved())
        )

    def _saved_page(self, title: str, message: str, destination: str) -> web.Response:
        return self._page(
            title,
            f"""<section class="card centered"><span class="success">已保存</span>
            <h1>{_h(title)}</h1><p>{_h(message)}</p>
            <a class="button" href="{_h(destination)}">返回</a></section>""",
        )

    async def _notify_saved(self) -> None:
        result = self.on_saved()
        if result is not None:
            await result

    def _session(self, request: web.Request) -> tuple[float, str] | None:
        token = request.cookies.get(COOKIE_NAME, "")
        session = self.sessions.get(token)
        if session is None:
            return None
        if session[0] <= time.monotonic():
            self.sessions.pop(token, None)
            return None
        refreshed = (time.monotonic() + SESSION_SECONDS, session[1])
        self.sessions[token] = refreshed
        return refreshed

    def _prune_sessions(self) -> None:
        now = time.monotonic()
        self.sessions = {
            token: session for token, session in self.sessions.items() if session[0] > now
        }

    def _messages(self, account: str, query: str) -> list[dict]:
        database = self.config.session.parent / "events.sqlite3"
        connection = sqlite3.connect(f"{database.resolve().as_uri()}?mode=ro", uri=True)
        try:
            rows = connection.execute(
                """SELECT account_index, account, sender, text, received_at
                   FROM messages
                   WHERE (? = '' OR CAST(account_index AS TEXT) = ?)
                     AND (? = '' OR sender LIKE ? ESCAPE '\\' OR text LIKE ? ESCAPE '\\')
                   ORDER BY received_at DESC, rowid DESC
                   LIMIT 200""",
                (
                    account,
                    account,
                    query,
                    f"%{_like(query)}%",
                    f"%{_like(query)}%",
                ),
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
        ]

    def _accounts_view(self, csrf: str, accounts: list[dict], error: str) -> str:
        cards = []
        for index, account in enumerate(accounts):
            number = _account_number(account)
            label = str(account.get("label", ""))
            states = []
            if account.get("login_expired") is True:
                states.append('<span class="tag warning">登录已过期</span>')
            elif _account_has_credentials(account):
                states.append('<span class="tag">凭据完整</span>')
            else:
                states.append('<span class="tag warning">凭据不完整</span>')
            parking = "已开启停泊" if str(account.get("cs_forward", "")) == "2" else "未开启停泊"
            states.append(f'<span class="tag">{parking}</span>')
            cards.append(
                f"""<form method="post" action="/accounts/update" class="account-card">
                <input type="hidden" name="csrf" value="{_h(csrf)}">
                <input type="hidden" name="index" value="{index}">
                <div class="account-head"><div><p class="account-number">{_h(number)}</p>
                <div class="tags">{''.join(states)}</div></div><span class="index">#{index + 1}</span></div>
                {_field("账户名称", "label", label, placeholder="可选名称")}
                <div class="row-actions"><button name="action" value="update">保存名称</button>
                <button class="danger" name="action" value="delete">删除账户</button></div></form>"""
            )
        account_list = "".join(cards) or '<p class="empty">暂无账户</p>'
        return f"""{self._navigation("accounts", csrf)}{_error(error)}
        <section class="page-intro"><h1>账户管理</h1><p>当前共有 {len(accounts)} 个账户。敏感凭据不会显示在网页中。</p></section>
        <section class="account-list">{account_list}</section>
        <section class="card"><h2>导入 Rinkx 账户</h2>
        <p class="muted">从 Rinkx 导出账户 JSON，然后选择文件或直接粘贴。导入后会自动重新载入通话桥接。</p>
        <form method="post" action="/accounts/import" enctype="multipart/form-data" class="import-form">
          <input type="hidden" name="csrf" value="{_h(csrf)}">
          <label class="file-picker"><span>选择 JSON 文件（最大 512 KB）</span><input type="file" name="account_file" accept="application/json,.json"></label>
          <label>或粘贴 JSON<textarea name="account_json" rows="6" placeholder="粘贴 Rinkx 导出的 JSON"></textarea></label>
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
    ) -> str:
        options = ['<option value="">全部账户</option>']
        for index, account in enumerate(accounts):
            selected = " selected" if selected_account == str(index) else ""
            options.append(
                f'<option value="{index}"{selected}>#{index + 1} {_h(_account_number(account))}</option>'
            )
        items = []
        for message in messages:
            index = int(message["account_index"])
            account_name = (
                _account_number(accounts[index]) if 0 <= index < len(accounts) else str(message["account"])
            )
            items.append(
                f"""<article class="message-card"><div class="message-meta">
                <span>{_h(message['sender'] or '未知号码')}</span><span>账户 #{index + 1} · {_h(account_name)}</span>
                <time>{_h(message['received_at'])}</time></div>
                <p>{_h(message['text'])}</p></article>"""
            )
        message_list = "".join(items) or '<p class="empty">没有符合条件的短信</p>'
        return f"""{self._navigation("messages", csrf)}{_error(error)}
        <section class="page-intro"><h1>短信</h1><p>最多显示最近 200 条已接收短信。</p></section>
        <form method="get" action="/messages" class="card filters">
          <label>账户<select name="account">{''.join(options)}</select></label>
          {_field("搜索发送者或内容", "q", query, placeholder="输入关键词")}
          <button type="submit">筛选</button>
        </form><section class="message-list">{message_list}</section>"""

    def _navigation(self, active: str, csrf: str) -> str:
        links = []
        for key, href, label in (
            ("settings", "/", "设置"),
            ("accounts", "/accounts", "账户"),
            ("messages", "/messages", "短信"),
        ):
            current = ' class="active"' if key == active else ""
            links.append(f'<a href="{href}"{current}>{label}</a>')
        return f"""<header><a class="brand" href="/">JC</a><nav>{''.join(links)}</nav>
        <form method="post" action="/logout"><input type="hidden" name="csrf" value="{_h(csrf)}">
        <button class="quiet">退出</button></form></header>"""

    def _candidate(self, form) -> Config:
        def integer(name: str) -> int:
            try:
                return int(str(form.get(name, "")).strip())
            except ValueError as error:
                labels = {
                    "api_id": "API ID",
                    "target_user_id": "通话目标用户 ID",
                    "record_after_seconds": "无人接听等待秒数",
                    "web_port": "网页端口",
                }
                raise ValueError(f"{labels.get(name, name)}必须是数字") from error

        def path(name: str, current: pathlib.Path) -> pathlib.Path:
            value = str(form.get(name, "")).strip()
            if not value:
                return current
            parsed = pathlib.Path(value).expanduser()
            if parsed.is_absolute():
                return parsed.resolve()
            return (self.config.path.parent / parsed).resolve()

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
        return dataclasses.replace(
            self.config,
            api_key=api_key,
            api_id=integer("api_id"),
            bot_token=bot_token,
            target_user_id=target,
            allowed_user_ids=allowed,
            session=path("session", self.config.session),
            accounts=path("accounts", self.config.accounts),
            monitor=path("monitor", self.config.monitor),
            ca=path("ca", self.config.ca),
            record_after_seconds=integer("record_after_seconds"),
            verbose="verbose" in form,
            web=WebConfig(
                enabled=True,
                host=str(form.get("web_host", "")).strip(),
                port=integer("web_port"),
                password=password,
            ),
        )

    def _login_form(self, error: str) -> str:
        return f"""<section class="card login"><div class="mark">JC</div>
        <p class="eyebrow">JustCall 桥接</p><h1>管理中心</h1>
        <p class="muted">登录后管理 Telegram 转发、账户和短信。</p>
        {_error(error)}
        <form method="post" action="/login">
          <label>密码<input name="password" type="password" autocomplete="current-password" autofocus required></label>
          <button type="submit">登录</button>
        </form></section>"""

    def _configuration_form(self, csrf: str, error: str) -> str:
        config = self.config
        allowed = ", ".join(str(value) for value in config.allowed_user_ids)
        checked = " checked" if config.verbose else ""
        return f"""{self._navigation("settings", csrf)}{_error(error)}
        <section class="page-intro"><h1>设置</h1><p>修改后会先验证配置，再自动重新载入通话桥接。</p></section>
        <form method="post" action="/save" class="settings">
          <input type="hidden" name="csrf" value="{_h(csrf)}">
          <section class="card"><h2>Telegram</h2><p class="muted">密钥不会显示在网页中。留空可保留当前值。</p>
            <div class="grid">
              {_field("API ID", "api_id", str(config.api_id), "number", required=True)}
              {_field("API Hash", "api_key", "", "password", placeholder="留空保留当前 API Hash")}
              {_field("机器人令牌", "bot_token", "", "password", placeholder="留空保留当前令牌", wide=True)}
              {_field("通话目标用户 ID", "target_user_id", str(config.target_user_id), "number", required=True)}
              {_field("允许使用机器人的用户 ID", "allowed_user_ids", allowed, placeholder="123456789, 987654321")}
              {_field("Telegram 会话路径", "session", _display_path(config), wide=True)}
            </div>
          </section>
          <section class="card"><h2>通话桥接</h2>
            <div class="grid">
              {_field("账户文件", "accounts", _display_path(config, config.accounts), wide=True)}
              {_field("监听程序", "monitor", _display_path(config, config.monitor))}
              {_field("Router CA", "ca", _display_path(config, config.ca))}
              {_field("无人接听等待秒数", "record_after_seconds", str(config.record_after_seconds), "number", required=True)}
              <label class="check"><input name="verbose" type="checkbox"{checked}><span>详细诊断<small>记录信令时序和媒体计数，不记录凭据或原始音频。</small></span></label>
            </div>
          </section>
          <section class="card"><h2>网页访问</h2>
            <div class="grid">
              {_field("监听地址", "web_host", config.web.host, placeholder="127.0.0.1")}
              {_field("端口", "web_port", str(config.web.port), "number", required=True)}
              {_field("新密码", "new_password", "", "password", placeholder="留空保留当前密码")}
              {_field("确认新密码", "confirm_password", "", "password", placeholder="再次输入新密码")}
            </div>
          </section>
          <div class="actions"><p>配置文件会以仅限所有者访问的权限原子写入。</p><button type="submit">保存并重新载入</button></div>
        </form>"""

    def _page(self, title: str, body: str, status: int = 200) -> web.Response:
        document = f"""<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1"><title>{_h(title)} · JustCall</title>
        <style>{_CSS}</style></head><body><main>{body}</main></body></html>"""
        return web.Response(text=document, content_type="text/html", status=status)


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


def _display_path(config: Config, path: pathlib.Path | None = None) -> str:
    selected = config.session if path is None else path
    try:
        return str(selected.relative_to(config.path.parent))
    except ValueError:
        return str(selected)


def _account_number(account: dict) -> str:
    e164 = str(account.get("e164") or account.get("user_id") or "").strip()
    if e164:
        return e164
    country = str(account.get("country_code", "")).strip().lstrip("+")
    return f"+{country}{str(account.get('mobile', '')).strip()}"


def _account_has_credentials(account: dict) -> bool:
    return bool(
        str(account.get("http_token", "")).strip()
        and str(account.get("phone_login_token", "")).strip()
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
        "justcall record_after_seconds must be positive": "无人接听等待秒数必须大于 0",
        "web host is required": "网页监听地址不能为空",
        "web port must be between 1 and 65535": "网页端口必须在 1 到 65535 之间",
        "web password must contain at least 10 characters": "网页密码至少需要 10 个字符",
        "new passwords do not match": "两次输入的新密码不一致",
        "new password must contain at least 10 characters": "新密码至少需要 10 个字符",
    }
    if message in translations:
        return translations[message]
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


def _h(value: object) -> str:
    return html.escape(str(value), quote=True)


_CSS = """
:root{color-scheme:light;--ink:#16221d;--muted:#607068;--line:#dce6df;--paper:#fff;--accent:#137a4b;--soft:#edf7f1;--danger:#a62929}*{box-sizing:border-box;font-weight:400!important}body{margin:0;background:#f4f7f5;color:var(--ink);font:15px/1.5 ui-sans-serif,system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}main{width:min(920px,calc(100% - 32px));margin:32px auto 80px}header{display:flex;align-items:center;gap:20px;margin-bottom:34px}.brand{width:42px;height:42px;border-radius:12px;display:grid;place-items:center;background:var(--accent);color:#fff;text-decoration:none}nav{display:flex;gap:6px;flex:1}nav a{color:var(--muted);padding:8px 13px;border-radius:9px;text-decoration:none}nav a.active{background:var(--soft);color:var(--accent)}h1{font-size:clamp(30px,5vw,44px);line-height:1.08;letter-spacing:-.035em;margin:4px 0}h2{font-size:20px;margin:0 0 18px}.page-intro{margin-bottom:24px}.page-intro p{color:var(--muted);margin:8px 0}.eyebrow{letter-spacing:.12em;font-size:12px;color:var(--accent);margin:0}.muted,.actions p{color:var(--muted)}.card{background:var(--paper);border:1px solid var(--line);border-radius:18px;padding:26px;box-shadow:0 10px 35px rgba(29,65,46,.06)}.settings,.account-list,.message-list{display:grid;gap:18px}.grid{display:grid;grid-template-columns:1fr 1fr;gap:18px}.wide{grid-column:1/-1}label{display:grid;gap:7px}input,textarea,select{width:100%;border:1px solid #bdccc3;border-radius:10px;padding:11px 12px;background:#fbfdfc;color:var(--ink);font:inherit;outline:none}textarea{resize:vertical;min-height:120px}input:focus,textarea:focus,select:focus{border-color:var(--accent);box-shadow:0 0 0 3px rgba(19,122,75,.12)}button,.button{border:0;border-radius:10px;background:var(--accent);color:#fff;padding:11px 18px;font:inherit;cursor:pointer;text-decoration:none;display:inline-block}.quiet{background:transparent;color:var(--muted);border:1px solid var(--line)}.danger{background:#fff;color:var(--danger);border:1px solid #eccaca}.actions{display:flex;align-items:center;justify-content:space-between;gap:20px}.actions p{margin:0;max-width:550px}.login{max-width:440px;margin:12vh auto}.login form,.import-form{display:grid;gap:18px;margin-top:24px}.file-picker{position:relative;border:1px dashed #9fb4a7;border-radius:10px;padding:14px;text-align:center;color:var(--accent);cursor:pointer}.file-picker input{position:absolute;inset:0;opacity:0;cursor:pointer}.mark{width:48px;height:48px;border-radius:14px;display:grid;place-items:center;background:var(--accent);color:white;margin-bottom:24px}.error{background:#fff0f0;color:var(--danger);border:1px solid #f1cccc;border-radius:10px;padding:10px 12px}.check{grid-column:1/-1;display:flex;align-items:center;padding:13px;border:1px solid var(--line);border-radius:10px}.check input{width:18px;height:18px;margin:0 12px 0 0}.check span{display:grid}.check small{color:var(--muted)}.centered{text-align:center;max-width:560px;margin:15vh auto}.centered .button{margin-top:12px}.success{color:var(--accent);letter-spacing:.12em;font-size:12px}.account-card{background:var(--paper);border:1px solid var(--line);border-radius:16px;padding:22px;display:grid;grid-template-columns:1fr auto;gap:18px;align-items:end}.account-head{grid-column:1/-1;display:flex;justify-content:space-between;align-items:start}.account-number{font-size:20px;margin:0 0 8px}.index{color:var(--muted)}.tags{display:flex;flex-wrap:wrap;gap:7px}.tag{background:var(--soft);color:var(--accent);border-radius:999px;padding:3px 9px;font-size:12px}.tag.warning{background:#fff2df;color:#8c5818}.row-actions{display:flex;gap:8px}.filters{display:grid;grid-template-columns:220px 1fr auto;align-items:end;gap:14px;margin-bottom:18px}.message-card{background:var(--paper);border:1px solid var(--line);border-radius:14px;padding:18px 20px}.message-meta{display:flex;flex-wrap:wrap;gap:8px 18px;color:var(--muted);font-size:13px}.message-card p{margin:12px 0 0;white-space:pre-wrap;overflow-wrap:anywhere}.empty{border:1px dashed #bdccc3;border-radius:14px;padding:30px;text-align:center;color:var(--muted)}@media(max-width:650px){main{margin-top:20px}header{gap:10px;align-items:center}nav{gap:0}nav a{padding:7px 9px}.grid,.filters{grid-template-columns:1fr}.wide{grid-column:auto}.actions{align-items:stretch;flex-direction:column}.actions button{width:100%}.card{padding:20px}.account-card{grid-template-columns:1fr}.row-actions{justify-content:stretch}.row-actions button{flex:1}}
"""

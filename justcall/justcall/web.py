from __future__ import annotations

import asyncio
import dataclasses
import hmac
import html
import logging
import pathlib
import re
import secrets
import time
from collections.abc import Awaitable, Callable

from aiohttp import web

from .config import Config, WebConfig, save_config, validate_runtime


log = logging.getLogger(__name__)

COOKIE_NAME = "justcall_admin"
SESSION_SECONDS = 12 * 60 * 60


def _set_security_headers(response: web.StreamResponse) -> None:
    response.headers["Cache-Control"] = "no-store"
    response.headers["Content-Security-Policy"] = (
        "default-src 'none'; style-src 'unsafe-inline'; "
        "form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
    )
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"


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
        app = web.Application(client_max_size=64 * 1024, middlewares=[self._headers])
        app.add_routes(
            [
                web.get("/", self.index),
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
        return self._page("Sign in", self._login_form(""))

    async def login(self, request: web.Request) -> web.Response:
        form = await request.post()
        password = str(form.get("password", ""))
        if not hmac.compare_digest(
            password.encode("utf-8"), self.config.web.password.encode("utf-8")
        ):
            await asyncio.sleep(0.5)
            return self._page(
                "Sign in", self._login_form("Incorrect password."), status=401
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
            error = f"Call bridge is stopped: {runtime_error}"
        return self._page("Configuration", self._configuration_form(session[1], error))

    async def save(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is None:
            raise web.HTTPFound("/login")
        form = await request.post()
        if not secrets.compare_digest(str(form.get("csrf", "")), session[1]):
            raise web.HTTPForbidden(text="Invalid form token")
        try:
            candidate = self._candidate(form)
            validate_runtime(candidate)
            save_config(candidate)
        except (TypeError, ValueError, OSError) as error:
            return self._page(
                "Configuration",
                self._configuration_form(session[1], str(error)),
                status=400,
            )
        self.config = candidate
        asyncio.get_running_loop().call_later(
            0.5, lambda: asyncio.create_task(self._notify_saved())
        )
        return self._page(
            "Saved",
            """<section class="card centered"><span class="success">Saved</span>
            <h1>Configuration updated</h1>
            <p>The call bridge is reloading. Reopen this page in a few seconds.</p>
            <a class="button" href="/">Open configuration</a></section>""",
        )

    async def logout(self, request: web.Request) -> web.Response:
        session = self._session(request)
        if session is not None:
            form = await request.post()
            if not secrets.compare_digest(str(form.get("csrf", "")), session[1]):
                raise web.HTTPForbidden(text="Invalid form token")
            token = request.cookies.get(COOKIE_NAME, "")
            self.sessions.pop(token, None)
        response = web.Response(status=303, headers={"Location": "/login"})
        response.del_cookie(COOKIE_NAME)
        return response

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

    def _candidate(self, form) -> Config:
        def integer(name: str) -> int:
            try:
                return int(str(form.get(name, "")).strip())
            except ValueError as error:
                raise ValueError(f"{name.replace('_', ' ')} must be a number") from error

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
            raise ValueError("allowed user IDs must be numbers separated by commas") from error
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
        <p class="eyebrow">JustCall bridge</p><h1>Configuration</h1>
        <p class="muted">Sign in to manage Telegram forwarding and the call bridge.</p>
        {_error(error)}
        <form method="post" action="/login">
          <label>Password<input name="password" type="password" autocomplete="current-password" autofocus required></label>
          <button type="submit">Sign in</button>
        </form></section>"""

    def _configuration_form(self, csrf: str, error: str) -> str:
        config = self.config
        allowed = ", ".join(str(value) for value in config.allowed_user_ids)
        checked = " checked" if config.verbose else ""
        return f"""<header><div><p class="eyebrow">JustCall bridge</p><h1>Configuration</h1></div>
        <form method="post" action="/logout"><input type="hidden" name="csrf" value="{_h(csrf)}"><button class="quiet">Sign out</button></form></header>
        {_error(error)}
        <form method="post" action="/save" class="settings">
          <input type="hidden" name="csrf" value="{_h(csrf)}">
          <section class="card"><h2>Telegram</h2><p class="muted">Secret fields are never displayed. Leave them blank to keep the current value.</p>
            <div class="grid">
              {_field("API ID", "api_id", str(config.api_id), "number", required=True)}
              {_field("API hash", "api_key", "", "password", placeholder="Keep current API hash")}
              {_field("Bot token", "bot_token", "", "password", placeholder="Keep current bot token", wide=True)}
              {_field("Call target user ID", "target_user_id", str(config.target_user_id), "number", required=True)}
              {_field("Allowed bot user IDs", "allowed_user_ids", allowed, placeholder="123456789, 987654321")}
              {_field("Session path", "session", _display_path(config), wide=True)}
            </div>
          </section>
          <section class="card"><h2>Call bridge</h2>
            <div class="grid">
              {_field("Accounts export", "accounts", _display_path(config, config.accounts), wide=True)}
              {_field("Monitor binary", "monitor", _display_path(config, config.monitor))}
              {_field("Router CA", "ca", _display_path(config, config.ca))}
              {_field("Record after unanswered seconds", "record_after_seconds", str(config.record_after_seconds), "number", required=True)}
              <label class="check"><input name="verbose" type="checkbox"{checked}><span><strong>Verbose diagnostics</strong><small>Log signaling timing and media counters without credentials or raw audio.</small></span></label>
            </div>
          </section>
          <section class="card"><h2>Web access</h2>
            <div class="grid">
              {_field("Listen address", "web_host", config.web.host, placeholder="127.0.0.1")}
              {_field("Port", "web_port", str(config.web.port), "number", required=True)}
              {_field("New password", "new_password", "", "password", placeholder="Leave blank to keep current password")}
              {_field("Confirm new password", "confirm_password", "", "password", placeholder="Repeat the new password")}
            </div>
          </section>
          <div class="actions"><p>Saving validates every path, writes the file atomically, and reloads the bridge.</p><button type="submit">Save and reload</button></div>
        </form>"""

    def _page(self, title: str, body: str, status: int = 200) -> web.Response:
        document = f"""<!doctype html><html lang="en"><head><meta charset="utf-8">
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


def _error(message: str) -> str:
    return f'<p class="error" role="alert">{_h(message)}</p>' if message else ""


def _h(value: object) -> str:
    return html.escape(str(value), quote=True)


_CSS = """
:root{color-scheme:light;--ink:#16221d;--muted:#607068;--line:#dce6df;--paper:#fff;--accent:#137a4b;--soft:#edf7f1;--danger:#a62929}*{box-sizing:border-box}body{margin:0;background:#f4f7f5;color:var(--ink);font:15px/1.5 ui-sans-serif,system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}main{width:min(920px,calc(100% - 32px));margin:48px auto 80px}header{display:flex;align-items:end;justify-content:space-between;margin-bottom:24px}h1{font-size:clamp(30px,5vw,46px);line-height:1.05;letter-spacing:-.04em;margin:4px 0}h2{font-size:20px;margin:0 0 18px}.eyebrow{text-transform:uppercase;letter-spacing:.14em;font-size:12px;font-weight:750;color:var(--accent);margin:0}.muted,.actions p{color:var(--muted)}.card{background:var(--paper);border:1px solid var(--line);border-radius:18px;padding:26px;box-shadow:0 10px 35px rgba(29,65,46,.06)}.settings{display:grid;gap:18px}.grid{display:grid;grid-template-columns:1fr 1fr;gap:18px}.wide{grid-column:1/-1}label{display:grid;gap:7px;font-weight:650}input{width:100%;border:1px solid #bdccc3;border-radius:10px;padding:11px 12px;background:#fbfdfc;color:var(--ink);font:inherit;outline:none}input:focus{border-color:var(--accent);box-shadow:0 0 0 3px rgba(19,122,75,.12)}button,.button{border:0;border-radius:10px;background:var(--accent);color:#fff;padding:11px 18px;font:inherit;font-weight:750;cursor:pointer;text-decoration:none;display:inline-block}.quiet{background:transparent;color:var(--muted);border:1px solid var(--line)}.actions{display:flex;align-items:center;justify-content:space-between;gap:20px}.actions p{margin:0;max-width:550px}.login{max-width:440px;margin:12vh auto}.login form{display:grid;gap:18px;margin-top:24px}.mark{width:48px;height:48px;border-radius:14px;display:grid;place-items:center;background:var(--accent);color:white;font-weight:850;margin-bottom:24px}.error{background:#fff0f0;color:var(--danger);border:1px solid #f1cccc;border-radius:10px;padding:10px 12px}.check{grid-column:1/-1;display:flex;align-items:center;padding:13px;border:1px solid var(--line);border-radius:10px}.check input{width:18px;height:18px;margin:0 12px 0 0}.check span{display:grid}.check small{font-weight:400;color:var(--muted)}.centered{text-align:center;max-width:560px;margin:15vh auto}.centered .button{margin-top:12px}.success{color:var(--accent);font-weight:800;text-transform:uppercase;letter-spacing:.12em;font-size:12px}@media(max-width:650px){main{margin-top:28px}.grid{grid-template-columns:1fr}.wide{grid-column:auto}.actions{align-items:stretch;flex-direction:column}.actions button{width:100%}.card{padding:20px}}
"""

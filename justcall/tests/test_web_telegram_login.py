import asyncio
import pathlib
import re
import sqlite3
import time
from types import SimpleNamespace

import pytest
from aiohttp.test_utils import TestClient, TestServer
from telethon import errors, functions, types
from telethon.client import auth as telethon_auth

from justcall.config import load_config
from justcall.web import WebAdmin
import justcall.web as web_module


PASSWORD = "  synthetic password with spaces  "


def protocol_client(monkeypatch, early_password_error=None):
    clients = []

    class Client(telethon_auth.AuthMethods):
        """Run Telethon's real auth methods against scripted RPC responses."""

        def __init__(self, session, api_id, api_hash):
            self.path = pathlib.Path(f"{session}.session")
            self.api_id, self.api_hash = api_id, api_hash
            self._phone, self._phone_code_hash = None, {}
            self.authorized = False
            self.disconnected = False
            self.requests = []
            self.passwords = []
            clients.append(self)

        async def connect(self):
            with sqlite3.connect(self.path) as connection:
                connection.execute("CREATE TABLE sessions(auth_key BLOB)")
                connection.execute("INSERT INTO sessions VALUES (?)", (b"transport-key",))

        async def disconnect(self):
            self.disconnected = True

        async def get_me(self):
            return SimpleNamespace(id=123) if self.authorized else None

        async def _on_login(self, user):
            self.authorized = True
            with sqlite3.connect(self.path) as connection:
                connection.execute("UPDATE sessions SET auth_key = ?", (b"authorized-key",))
            return user

        async def __call__(self, request):
            self.requests.append(type(request))
            if isinstance(request, functions.auth.SendCodeRequest):
                if early_password_error is not None:
                    raise early_password_error(request=request)
                return types.auth.SentCode(type=types.auth.SentCodeTypeApp(length=5), phone_code_hash="synthetic-hash")
            if isinstance(request, functions.auth.SignInRequest):
                if request.phone_code == "00000":
                    raise errors.PhoneCodeInvalidError(request=request)
                if request.phone_code == "99999":
                    raise errors.PhoneCodeExpiredError(request=request)
                assert request.phone_code == "12345"
                raise errors.SessionPasswordNeededError(request=request)
            if isinstance(request, functions.account.GetPasswordRequest):
                return object()
            if isinstance(request, functions.auth.CheckPasswordRequest):
                self.passwords.append(request.password)
                if request.password != PASSWORD:
                    raise errors.PasswordHashInvalidError(request=request)
                return SimpleNamespace(user=SimpleNamespace(id=123))
            raise AssertionError(type(request))

    # This test exercises auth state transitions, not Telegram's SRP algorithm.
    monkeypatch.setattr(telethon_auth.pwd_mod, "compute_check", lambda _parameters, password: password)
    monkeypatch.setattr(web_module, "TelegramClient", Client)
    return clients


async def setup_admin(tmp_path):
    config_path = tmp_path / "config.toml"
    config_path.write_text('[telegram]\napi_id=123\napi_key="synthetic-key"\n[web]\npassword="admin-password"\n')
    config = load_config(config_path)
    config.session.parent.mkdir(parents=True, exist_ok=True)
    target = pathlib.Path(f"{config.session}.session")
    with sqlite3.connect(target) as connection:
        connection.execute("CREATE TABLE sessions(auth_key BLOB)")
        connection.execute("INSERT INTO sessions VALUES (?)", (b"previous-account",))
    admin = WebAdmin(config, lambda: None)
    reloads = []
    admin._schedule_reload = lambda: reloads.append(True)
    browser = TestClient(TestServer(admin.application()))
    await browser.start_server()
    await browser.post("/login", data={"password": "admin-password"})
    page = await (await browser.get("/providers/telegram-user")).text()
    csrf = re.search(r'name="csrf" value="([^"]+)"', page).group(1)
    return admin, browser, csrf, target, reloads


@pytest.mark.parametrize("early_error", [None, errors.SessionPasswordNeededError, errors.PhonePasswordProtectedError])
def test_two_step_login_preserves_session_and_retries_password(tmp_path, monkeypatch, caplog, early_error):
    async def exercise():
        clients = protocol_client(monkeypatch, early_error)
        admin, browser, csrf, target, reloads = await setup_admin(tmp_path)
        original = target.read_bytes()
        try:
            response = await browser.post("/providers/telegram-user/send-code", data={"phone": "+8613800000000"})
            assert response.status == 403
            assert clients == []
            response = await browser.post("/providers/telegram-user/send-code", data={"csrf": csrf, "phone": "+8613800000000"})
            assert response.status == 200
            client = clients[0]
            login = next(iter(admin.telegram_logins.values()))
            assert client is login.client and client.path.is_file()
            if early_error is None:
                assert not login.needs_password
                response = await browser.post("/providers/telegram-user/verify", data={"csrf": csrf, "code": "00000"})
                assert response.status == 400
                assert 'name="code"' in await response.text()
                assert "PhoneCodeInvalidError" in caplog.text
                before = list(client.requests)
                response = await browser.post("/providers/telegram-user/verify", data={"csrf": csrf, "code": " \t "})
                assert response.status == 400
                assert client.requests == before  # No accidental second SendCode.
                assert not login.authenticated
                response = await browser.post("/providers/telegram-user/verify", data={"csrf": csrf, "code": "12345"})
                assert response.status == 200
            page = await response.text()
            assert 'name="password"' in page
            assert login.needs_password and not login.authenticated
            assert not client.disconnected
            assert target.read_bytes() == original
            # Reloading the page keeps the same pending password challenge.
            page = await (await browser.get("/providers/telegram-user")).text()
            assert 'name="password"' in page
            response = await browser.post("/providers/telegram-user/verify", data={"csrf": csrf, "password": "wrong-secret"})
            assert response.status == 400
            page = await response.text()
            assert "两步验证密码不正确" in page
            assert "wrong-secret" not in page
            assert next(iter(admin.telegram_logins.values())) is login
            assert not client.disconnected and target.read_bytes() == original
            response = await browser.post("/providers/telegram-user/verify", data={"csrf": csrf, "password": PASSWORD})
            assert response.status == 200
            assert "Telegram 用户已登录" in await response.text()
            assert client.passwords == ["wrong-secret", PASSWORD]
            assert client.authorized and client.disconnected
            assert not admin.telegram_logins and not client.path.exists()
            assert reloads == [True]
            with sqlite3.connect(target) as connection:
                assert connection.execute("SELECT auth_key FROM sessions").fetchone()[0] == b"authorized-key"
            assert PASSWORD not in admin.config.path.read_text()
            assert PASSWORD not in caplog.text and "wrong-secret" not in caplog.text
        finally:
            await browser.close()
            await admin.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("expired_flow", [False, True])
def test_expired_code_or_flow_restarts_without_overwriting_saved_session(tmp_path, monkeypatch, caplog, expired_flow):
    async def exercise():
        clients = protocol_client(monkeypatch)
        admin, browser, csrf, target, reloads = await setup_admin(tmp_path)
        original = target.read_bytes()
        try:
            await browser.post("/providers/telegram-user/send-code", data={"csrf": csrf, "phone": "+8613800000000"})
            login = next(iter(admin.telegram_logins.values()))
            if expired_flow:
                login.expires_at = time.monotonic() - 1
            response = await browser.post("/providers/telegram-user/verify", data={"csrf": csrf, "code": "99999"})
            assert response.status == 400
            page = await response.text()
            assert 'name="phone"' in page and 'name="code"' not in page
            assert not login.authenticated and not admin.telegram_logins
            assert clients[0].disconnected and not clients[0].path.exists()
            assert not reloads and target.read_bytes() == original
            if not expired_flow:
                assert "PhoneCodeExpiredError" in caplog.text
                assert "99999" not in caplog.text and "13800000000" not in caplog.text
        finally:
            await browser.close()
            await admin.close()
    asyncio.run(exercise())


def test_pending_code_and_two_step_password_survive_unauthorized_bridge_retries(tmp_path, monkeypatch):
    from justcall import daemon

    async def exercise():
        clients = protocol_client(monkeypatch)
        config_path = tmp_path / "config.toml"
        config_path.write_text('[telegram]\napi_id=123\napi_key="synthetic-key"\n[web]\npassword="admin-password"\n')
        config = load_config(config_path)
        target = pathlib.Path(f"{config.session}.session")
        assert not target.exists()
        admins = []
        ready, fail_bridge = asyncio.Event(), asyncio.Event()
        starts = asyncio.Queue()

        class Admin(WebAdmin):
            async def start(self):
                self.browser = TestClient(TestServer(self.application()))
                await self.browser.start_server()
                self._schedule_reload = lambda: None
                admins.append(self)
                ready.set()

            async def close(self):
                await self.browser.close()
                await super().close()

        async def unauthorized_bridge(_config, _mobile, _admin):
            starts.put_nowait(True)
            await fail_bridge.wait()
            fail_bridge.clear()
            # Same startup failure raised by TelegramSink.start for a session
            # that has not yet completed Telegram user authentication.
            raise RuntimeError("Telegram session is not authorized")

        monkeypatch.setattr(daemon, "WebAdmin", Admin)
        monkeypatch.setattr(daemon, "validate_runtime", lambda _config: None)
        monkeypatch.setattr(daemon, "run", unauthorized_bridge)
        monkeypatch.setattr(daemon, "BRIDGE_RESTART_DELAY", 0.001)
        service = asyncio.create_task(daemon.serve(config_path))
        try:
            await asyncio.wait_for(ready.wait(), 1)
            await asyncio.wait_for(starts.get(), 1)
            admin = admins[0]
            browser = admin.browser
            await browser.post("/login", data={"password": "admin-password"})
            page = await (await browser.get("/providers/telegram-user")).text()
            csrf = re.search(r'name="csrf" value="([^"]+)"', page).group(1)
            await browser.post("/providers/telegram-user/send-code", data={"csrf": csrf, "phone": "+8613800000000"})
            login = next(iter(admin.telegram_logins.values()))
            fail_bridge.set()
            await asyncio.wait_for(starts.get(), 1)
            assert admins == [admin]
            assert next(iter(admin.telegram_logins.values())) is login
            assert not clients[0].disconnected and clients[0].path.exists()
            response = await browser.post("/providers/telegram-user/verify", data={"csrf": csrf, "code": "12345"})
            assert response.status == 200 and login.needs_password
            fail_bridge.set()
            await asyncio.wait_for(starts.get(), 1)
            assert admins == [admin]
            assert next(iter(admin.telegram_logins.values())) is login
            page = await (await browser.get("/providers/telegram-user")).text()
            assert 'name="password"' in page
            response = await browser.post("/providers/telegram-user/verify", data={"csrf": csrf, "password": PASSWORD})
            assert response.status == 200
            assert target.is_file() and not admin.telegram_logins
        finally:
            service.cancel()
            await asyncio.gather(service, return_exceptions=True)
    asyncio.run(exercise())


@pytest.mark.parametrize("stage", ["send_code_request", "sign_in", "code_challenge"])
def test_logout_during_telegram_rpc_cannot_save_a_pending_or_authorized_session(tmp_path, monkeypatch, stage):
    async def exercise():
        clients = protocol_client(monkeypatch, errors.SessionPasswordNeededError if stage == "sign_in" else None)
        admin, browser, csrf, target, reloads = await setup_admin(tmp_path)
        original = target.read_bytes()
        started, release = asyncio.Event(), asyncio.Event()
        pending = None
        # Delay the response after the Telegram RPC has already succeeded.
        client_type = web_module.TelegramClient
        method_name = "send_code_request" if stage == "send_code_request" else "sign_in"
        method = getattr(client_type, method_name)
        async def delayed(client, *args, **kwargs):
            try:
                return await method(client, *args, **kwargs)
            finally:
                started.set()
                await release.wait()
        try:
            if stage != "send_code_request":
                response = await browser.post("/providers/telegram-user/send-code", data={
                    "csrf": csrf, "phone": "+8613800000000"})
                assert response.status == 200
                endpoint = "verify"
                form = {"csrf": csrf, **({"password": PASSWORD} if stage == "sign_in" else {"code": "12345"})}
            else:
                endpoint, form = "send-code", {"csrf": csrf, "phone": "+8613800000000"}
            monkeypatch.setattr(client_type, method_name, delayed)
            pending = asyncio.create_task(browser.post("/providers/telegram-user/" + endpoint, data=form))
            await asyncio.wait_for(started.wait(), 1)
            response = await browser.post("/logout", data={"csrf": csrf}, allow_redirects=False)
            assert response.status == 303
            release.set()
            response = await asyncio.wait_for(pending, 1)
            assert response.status == 403
            assert target.read_bytes() == original
            assert not admin.telegram_logins and not reloads
            assert clients[0].disconnected and not clients[0].path.exists()
        finally:
            release.set()
            if pending is not None:
                await asyncio.gather(pending, return_exceptions=True)
            await browser.close()
            await admin.close()
    asyncio.run(exercise())

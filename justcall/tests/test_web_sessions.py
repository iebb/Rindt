import asyncio
import re

from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config
from justcall.web import COOKIE_NAME, WebAdmin
from justcall.web_sessions import AdminSessions, SESSION_SECONDS


def test_sessions_survive_reload_but_expire_and_revoke(tmp_path, monkeypatch) -> None:
    path = tmp_path / ".local" / "web-sessions.sqlite3"
    store = AdminSessions(path)
    token, csrf = store.create("first-password")
    reloaded = AdminSessions(path)
    assert reloaded.get(token, "first-password")[1] == csrf
    assert reloaded.get(token, "changed-password") is None

    token, _ = store.create("first-password")
    import justcall.web_sessions as sessions_module
    now = sessions_module.time.time()
    monkeypatch.setattr(sessions_module.time, "time", lambda: now + SESSION_SECONDS + 1)
    assert reloaded.get(token, "first-password") is None


def test_password_change_preserves_saving_browser_only(tmp_path) -> None:
    store = AdminSessions(tmp_path / "sessions.sqlite3")
    current, csrf = store.create("first-password")
    other, _ = store.create("first-password")
    store.change_password(current, csrf, "changed-password")
    assert store.get(current, "changed-password")[1] == csrf
    assert store.get(other, "changed-password") is None
    store.forget(current)
    assert AdminSessions(store.path).get(current, "changed-password") is None


def test_browser_cookie_survives_new_admin_and_logout(tmp_path) -> None:
    asyncio.run(_exercise_browser_restart(tmp_path))


async def _exercise_browser_restart(tmp_path) -> None:
    config_path = tmp_path / "config.toml"
    config_path.write_text('[web]\npassword = "initial-password"\n', encoding="utf-8")
    config = load_config(config_path)
    original = TestClient(TestServer(WebAdmin(config, lambda: None).application()))
    await original.start_server()
    try:
        login = await original.post(
            "/login", data={"password": "initial-password"}, allow_redirects=False
        )
        cookie = login.cookies[COOKIE_NAME].value
    finally:
        await original.close()

    restarted = TestClient(TestServer(WebAdmin(config, lambda: None).application()))
    await restarted.start_server()
    try:
        response = await restarted.get("/", headers={"Cookie": f"{COOKIE_NAME}={cookie}"})
        assert response.status == 200
        assert "通知规则" in await response.text()
        assert response.cookies[COOKIE_NAME]["max-age"] == str(SESSION_SECONDS)
        body = await response.text()
        csrf = re.search(r'name="csrf" value="([^"]+)"', body).group(1)
        # Arbitrary form input must reject cleanly, including non-ASCII tokens.
        malformed = await restarted.post("/logout", data={"csrf": "无效令牌"}, allow_redirects=False)
        assert malformed.status == 403
        response = await restarted.post("/logout", data={"csrf": csrf}, allow_redirects=False)
        assert response.status == 303
        assert response.cookies[COOKIE_NAME]["max-age"] == "0"
        response = await restarted.get(
            "/", headers={"Cookie": f"{COOKIE_NAME}={cookie}"}, allow_redirects=False
        )
        assert response.status == 302
        assert response.headers["Location"] == "/login"
    finally:
        await restarted.close()

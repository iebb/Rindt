import asyncio
import re
import uuid

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.config import load_config
from justcall.mobile import MobileBackend
from justcall.web import WebAdmin
from test_mobile import ACCOUNT, TOKEN, Writer, configuration, device


@pytest.mark.parametrize("revoke", ["password", "logout"])
def test_revoked_admin_cannot_finish_a_delayed_password_change(tmp_path, monkeypatch, revoke):
    async def exercise():
        path = tmp_path / "config.toml"
        path.write_text('[web]\npassword="initial-password"\n[notifications]\nmessage_telegram_bot=false\ncall_telegram_user=false\n')
        admin = WebAdmin(load_config(path), lambda: None)
        started, release = asyncio.Event(), asyncio.Event()
        original = web.Request.post
        async def delayed(request):
            if request.headers.get("X-Test-Delayed"):
                started.set()
                await release.wait()
            return await original(request)
        monkeypatch.setattr(web.Request, "post", delayed)
        server = TestServer(admin.application())
        first, owner = TestClient(server), TestClient(server)
        await first.start_server()
        await owner.start_server()
        pending = None
        try:
            async def login(client):
                await client.post('/login', data={'password': 'initial-password'})
                page = await (await client.get('/')).text()
                return re.search(r'name="csrf" value="([^"]+)"', page).group(1)
            first_csrf, owner_csrf = await login(first), await login(owner)
            pending = asyncio.create_task(first.post('/save', headers={'X-Test-Delayed': 'yes'}, data={
                'api_id': '0', 'target_user_id': '0', 'record_after_seconds': '20', 'csrf': first_csrf, 'new_password': 'attacker-password', 'confirm_password': 'attacker-password',
            }))
            await asyncio.wait_for(started.wait(), 1)
            expected_password = 'initial-password'
            if revoke == 'password':
                expected_password = 'new-owner-password'
                changed = await owner.post('/save', data={'api_id': '0', 'target_user_id': '0', 'record_after_seconds': '20', 'csrf': owner_csrf,
                    'new_password': expected_password, 'confirm_password': expected_password})
                assert changed.status == 200
            else:
                assert (await first.post('/logout', data={'csrf': first_csrf}, allow_redirects=False)).status == 303
            release.set()
            response = await asyncio.wait_for(pending, 1)
            assert response.status == 403
            assert load_config(path).web.password == expected_password
        finally:
            release.set()
            if pending is not None:
                await asyncio.gather(pending, return_exceptions=True)
            await first.close()
            await owner.close()
    asyncio.run(exercise())


@pytest.mark.parametrize('path', ['/api/mobile/device-token', '/api/mobile/session/acquire', '/api/mobile/preferences'])
def test_reload_started_while_reading_body_blocks_new_registration_or_ownership(tmp_path, monkeypatch, path):
    async def exercise():
        backend = MobileBackend(configuration(tmp_path))
        backend.devices['phone'] = device()
        writer = Writer()
        backend.attach_monitor(writer)
        backend.account_sessions.timeout = 0.01
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        started, release = asyncio.Event(), asyncio.Event()
        original = web.Request.json
        async def delayed(request, *args, **kwargs):
            if request.headers.get('X-Test-Delayed'):
                started.set()
                await release.wait()
            return await original(request, *args, **kwargs)
        monkeypatch.setattr(web.Request, 'json', delayed)
        key = 'rindt_' + 'x' * 43 if path.endswith('device-token') else TOKEN
        body = {'device_id': 'new-phone', 'environment': 'production'} if path.endswith('device-token') else {
            'device_id': 'phone', 'account': ACCOUNT, 'session_id': str(uuid.uuid4()), 'incoming_accounts': []}
        pending = asyncio.create_task(client.post(path, headers={
            'Authorization': 'Bearer ' + key, 'X-Test-Delayed': 'yes'}, json=body))
        try:
            await asyncio.wait_for(started.wait(), 1)
            backend.reloading = True
            release.set()
            response = await asyncio.wait_for(pending, 1)
            assert response.status == 503
            assert (await response.json())['code'] == 'reloading'
            assert set(backend.devices) == {'phone'}
            assert not backend.account_sessions.owners
            assert not writer.commands
        finally:
            release.set()
            await asyncio.gather(pending, return_exceptions=True)
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_revoked_device_cannot_finish_an_account_upload(tmp_path, monkeypatch):
    async def exercise():
        saved = []
        config = configuration(tmp_path)
        backend = MobileBackend(config, lambda: saved.append(True))
        key = "rindt_" + "z" * 43
        backend.devices["phone"] = {**device(), "key_hash": backend._key_hash(key), "approved": True}
        original_accounts = config.accounts.read_bytes()
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        started, release = asyncio.Event(), asyncio.Event()
        original = web.Request.read
        async def delayed(request):
            if request.path == "/api/mobile/accounts/import":
                started.set()
                await release.wait()
            return await original(request)
        monkeypatch.setattr(web.Request, "read", delayed)
        pending = asyncio.create_task(client.post("/api/mobile/accounts/import", headers={
            "Authorization": "Bearer " + key,
        }, json={"accounts": [{"country_code": "86", "mobile": "13800000001",
                             "http_token": "replacement", "sip_password_enc": "sip"}]}))
        try:
            await asyncio.wait_for(started.wait(), 1)
            await backend.revoke_device("phone")
            release.set()
            response = await asyncio.wait_for(pending, 1)
            assert response.status == 401
            assert not backend.devices
            assert config.accounts.read_bytes() == original_accounts
            assert not saved and not backend.reloading
        finally:
            release.set()
            await asyncio.gather(pending, return_exceptions=True)
            await client.close()
            await backend.close()
    asyncio.run(exercise())

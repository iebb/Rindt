import asyncio
import base64
import dataclasses
import json
from types import SimpleNamespace

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from justcall.account_routes import validate_account_routes
from justcall.config import telegram_enabled
from justcall.daemon import _dispatch
from justcall.mobile import MobileBackend
from justcall.telegram import TelegramSink
from test_mobile import ACCOUNT, TOKEN, Writer, configuration, device, ringing
from test_mobile_outgoing_route import Sink
from test_web_workflows import logged_in_admin

OTHER = "+8613800000002"
HEADERS = {"Authorization": "Bearer " + TOKEN}


def multi_backend(tmp_path, routes=("default", "default")):
    config = configuration(tmp_path)
    config = dataclasses.replace(config, api_id=123, api_key="synthetic-key", bot_token="synthetic-token", target_user_id=123, allowed_user_ids=(123,))
    definitions = [{"mobile": "13800000001", "country_code": "86", "incoming_route": routes[0]}, {"mobile": "13800000002", "country_code": "86", "incoming_route": routes[1]}]
    config.accounts.write_text(json.dumps({"accounts": definitions}))
    backend = MobileBackend(config)
    backend.devices = {name: {**device(), "accounts": [ACCOUNT, OTHER]} for name in ("one", "two")}
    writer = Writer()
    backend.attach_monitor(writer)
    return backend, writer


def test_busy_phone_does_not_hang_up_other_number_or_other_device(tmp_path):
    async def exercise():
        backend, writer = multi_backend(tmp_path)
        queues = {name: asyncio.Queue() for name in backend.devices}
        backend.connections = {name: (None, queue) for name, queue in queues.items()}
        # Phone one owns number A locally; number B keeps receiving on Jochen.
        backend.account_sessions.owners[ACCOUNT] = {"device_id": "one", "session_id": "local-a"}
        event = {**ringing("same-id"), "account": OTHER, "account_index": 1}
        try:
            await backend.handle_event(event)
            for queue in queues.values():
                assert queue.get_nowait()["state"] == "ringing"
            await backend.command("one", {"type": "device_busy", "account": OTHER, "call_id": "same-id"})
            assert queues["one"].get_nowait()["reason"] == "device_busy"
            assert queues["two"].empty() and not writer.commands
            assert backend.calls[(1, "same-id")]["state"] == "ringing"
            await backend.command("one", {"type": "device_busy", "account": OTHER, "call_id": "same-id"})
            with pytest.raises(ValueError, match="not receiving"):
                await backend.command("one", {"type": "answer_call", "account": OTHER, "call_id": "same-id"})
            await backend.command("two", {"type": "answer_call", "account": OTHER, "call_id": "same-id"})
            assert writer.commands[-1]["type"] == "answer_call" and writer.commands[-1]["account_index"] == 1
            assert backend.account_sessions.owners[ACCOUNT]["device_id"] == "one"
            assert backend._snapshot("one")["calls"] == []
            assert backend._snapshot("two")["calls"][0]["call_id"] == "same-id"
            assert not any(command["type"] == "hangup_call" for command in writer.commands)
        finally:
            backend.connections.clear()
            await backend.close()
    asyncio.run(exercise())


def test_all_busy_only_falls_back_to_existing_recording_and_ends_that_recording(tmp_path):
    async def exercise():
        backend, writer = multi_backend(tmp_path)
        fallback = []
        async def record(event):
            fallback.append(event)
        backend.on_unanswered = record
        sink = Sink()
        try:
            await backend.handle_event(ringing())
            for name in backend.devices:
                await backend.command(name, {"type": "device_busy", "account": ACCOUNT, "call_id": "call-1"})
            assert len(fallback) == 1 and fallback[0]["record_only"] is True
            assert not writer.commands and (0, "call-1") in backend.recording_fallbacks
            await _dispatch({**ringing(), "state": "ended"}, sink, None, mobile=backend)
            assert sink.calls[-1]["state"] == "ended"
            assert not backend.recording_fallbacks and not backend.skipped_devices
        finally:
            await backend.close()
    asyncio.run(exercise())


def test_per_number_routes_apply_to_push_websocket_answer_and_tg_dispatch(tmp_path):
    async def exercise():
        backend, writer = multi_backend(tmp_path, ("telegram", "ios"))
        queues = {name: asyncio.Queue() for name in backend.devices}
        backend.connections = {name: (None, queue) for name, queue in queues.items()}
        pushes = []
        backend._push = lambda identifier, registration, payload, **kwargs: pushes.append((identifier, payload))
        sink = Sink()
        try:
            first = ringing("shared-provider-id")
            second = {**first, "account": OTHER, "account_index": 1}
            await _dispatch(first, sink, None, mobile=backend)
            assert sink.calls == [first] and not pushes and all(queue.empty() for queue in queues.values())
            await _dispatch(second, sink, None, mobile=backend)
            assert len(pushes) == 2 and all(payload["account"] == OTHER for _, payload in pushes)
            assert all(queue.get_nowait()["account"] == OTHER for queue in queues.values())
            with pytest.raises(ValueError, match="incoming call destination"):
                await backend.command("one", {"type": "answer_call", "account": ACCOUNT, "call_id": "shared-provider-id"})
            await backend.command("one", {"type": "answer_call", "account": OTHER, "call_id": "shared-provider-id"})
            assert writer.commands[-1]["account_index"] == 1
            states = backend._snapshot("one")["accounts"]
            assert [(state["incoming_route"], state["effective_incoming_route"]) for state in states] == [("telegram", "telegram"), ("ios", "ios")]
            assert telegram_enabled(backend.config)
            validate_account_routes(backend.config, list(backend.account_definitions.values()))
        finally:
            backend.connections.clear()
            await backend.close()
    asyncio.run(exercise())


def test_device_preference_sync_is_shared_preserves_sms_and_survives_old_registration(tmp_path):
    async def exercise():
        backend, writer = multi_backend(tmp_path)
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        try:
            denied = await client.post("/api/mobile/preferences", json={"device_id": "one", "incoming_accounts": [OTHER]})
            assert denied.status == 401
            response = await client.post("/api/mobile/preferences", headers=HEADERS, json={"device_id": "one", "incoming_accounts": [OTHER]})
            assert response.status == 200 and (await response.json())["incoming_accounts"] == [OTHER]
            registration = await client.post("/api/mobile/register", headers=HEADERS, json={"device_id": "one", **device(), "accounts": [ACCOUNT, OTHER]})
            assert (await registration.json())["incoming_accounts"] == [OTHER]
            response = await client.get("/api/mobile/accounts?device_id=one", headers=HEADERS)
            assert (await response.json())["incoming_accounts"] == [OTHER]
            ws = await client.ws_connect("/api/mobile/ws?device_id=one", headers=HEADERS)
            assert (await ws.receive_json())["incoming_accounts"] == [OTHER]
            await backend.handle_event(ringing())
            await backend.handle_event({"type": "sms", "account": ACCOUNT, "account_index": 0, "text": "still-delivered", "sender": "10086"})
            assert (await asyncio.wait_for(ws.receive_json(), 1))["text"] == "still-delivered"
            with pytest.raises(ValueError, match="not receiving"):
                await backend.command("one", {"type": "answer_call", "account": ACCOUNT, "call_id": "call-1"})
            assert not writer.commands
            response = await client.post("/api/mobile/preferences", headers=HEADERS, json={"device_id": "one", "incoming_accounts": []})
            assert response.status == 200 and (await response.json())["incoming_accounts"] == []
            await ws.close()
            restored = MobileBackend(backend.config)
            assert restored._incoming_accounts(restored.devices["one"]) == []
            assert restored.devices["one"]["accounts"] == [ACCOUNT, OTHER]
            await restored.close()
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


def test_web_route_settings_and_device_preferences_apply_same_server_record(tmp_path):
    async def exercise():
        backend, _ = multi_backend(tmp_path)
        admin, client, csrf = await logged_in_admin(backend.config, backend)
        admin.calls_active = lambda: False
        reloads = []
        admin._schedule_reload = lambda: reloads.append(True)
        try:
            page = await (await client.get("/accounts")).text()
            assert 'name="incoming_route"' in page and "沿用默认" in page
            preference = {"device_id": "one", "incoming_accounts": OTHER}
            assert (await client.post("/mobile/device", data=preference)).status == 403
            response = await client.post("/mobile/device", data=[("device_id", "one"), ("incoming_accounts", OTHER), ("csrf", csrf), ("editable_accounts", ACCOUNT), ("editable_accounts", OTHER)], headers={"Accept": "application/json"})
            assert response.status == 200 and backend._incoming_accounts(backend.devices["one"]) == [OTHER]
            assert not reloads
            response = await client.post("/accounts/update", data={"csrf": csrf, "account_key": ACCOUNT, "action": "update", "label": "Personal", "incoming_route": "telegram"}, headers={"Accept": "application/json"})
            assert response.status == 200 and reloads == [True]
            assert json.loads(backend.config.accounts.read_text())["accounts"][0]["incoming_route"] == "telegram"
            assert admin.reloading and backend.reloading
        finally:
            await client.close()
            await admin.close()
            await backend.close()
    asyncio.run(exercise())


def test_web_iphone_preferences_only_edit_ios_routes_and_preserve_hidden_choices(tmp_path):
    async def exercise():
        backend, _ = multi_backend(tmp_path, ("ios", "telegram"))
        admin, client, csrf = await logged_in_admin(backend.config, backend)
        try:
            page = await (await client.get("/mobile/device?device_id=one")).text()
            assert "iPhone 来电设置" in page and "由 Telegram 接听" in page
            assert f'name="incoming_accounts" value="{ACCOUNT}"' in page
            assert f'name="incoming_accounts" value="{OTHER}"' not in page
            selection = {"device_id": "one", "csrf": csrf, "editable_accounts": ACCOUNT}
            response = await client.post("/mobile/device", data=selection, headers={"Accept": "application/json"})
            assert response.status == 200 and backend._incoming_accounts(backend.devices["one"]) == [OTHER]
            # An API client also cannot erase a hidden Telegram preference.
            backend.set_incoming_accounts("one", [])
            assert backend._incoming_accounts(backend.devices["one"]) == [OTHER]
            backend.account_definitions[OTHER]["incoming_route"] = "ios"
            stale = await client.post("/mobile/device", data=selection, headers={"Accept": "application/json"})
            assert stale.status == 400 and "接听方式已更新" in (await stale.json())["error"]
            assert backend._incoming_accounts(backend.devices["one"]) == [OTHER]
            backend.account_definitions[OTHER]["incoming_route"] = "none"
            page = await (await client.get("/mobile/device?device_id=one")).text()
            assert "不转接" in page and f'name="incoming_accounts" value="{OTHER}"' not in page
            # Deliberately disabled preference remains disabled while hidden.
            backend.devices["one"]["incoming_accounts"] = [ACCOUNT]
            response = await client.post("/mobile/device", data=selection, headers={"Accept": "application/json"})
            assert response.status == 200 and backend._incoming_accounts(backend.devices["one"]) == []
        finally:
            await client.close()
            await admin.close()
            await backend.close()
    asyncio.run(exercise())


def test_tg_call_keys_busy_and_paused_accounts_are_isolated(tmp_path):
    async def exercise():
        backend, _ = multi_backend(tmp_path, ("telegram", "telegram"))
        sink = TelegramSink.__new__(TelegramSink)
        sink.ready = True
        sink.config = backend.config
        sink._incoming_routes = {ACCOUNT: "telegram", OTHER: "telegram"}
        sink._account_status = {0: (ACCOUNT, "online"), 1: (OTHER, "online")}
        sink._account_balances, sink._dial_choices = {}, {}
        sink._last_call, sink._call_done, sink._call_modes, sink._call_accounts, sink._recordings = {}, {}, {}, {}, {}
        sink._call_tasks, sink._ended_calls = set(), set()
        sink._active_call_id = None
        sink._call_lock = asyncio.Lock()
        sink.can_start_calls = lambda: True
        sink._monitor_input, sink._monitor_lock = Writer(), asyncio.Lock()
        gate = asyncio.Event()
        routes = []
        async def route(call_id, account_index, account, peer, **kwargs):
            routes.append((call_id, account_index))
            await gate.wait()
        sink._route_call = route
        try:
            first = {**ringing("collision"), "direction": "incoming"}
            second = {**first, "account": OTHER, "account_index": 1}
            await sink.incoming_call(first)
            await sink.incoming_call(second)
            await asyncio.sleep(0)
            assert routes == [("0:collision", 0)] and len(sink._call_tasks) == 1
            gate.set()
            await asyncio.gather(*sink._call_tasks)
            for key in ("0:collision", "1:collision"):
                sink._call_done[key] = asyncio.Event()
                sink._call_modes[key] = "voicemail"
                sink._recordings[key] = bytearray()
            await sink.incoming_call({**second, "state": "ended"})
            assert sink._call_done["1:collision"].is_set() and not sink._call_done["0:collision"].is_set()
            await sink.call_audio({**second, "audio": base64.b64encode(b"\x01\x00").decode()})
            assert sink._recordings["1:collision"] == b"\x01\x00" and not sink._recordings["0:collision"]
            await sink._send_monitor_command("1:collision", 1, "hangup_call")
            assert sink._monitor_input.commands[-1]["call_id"] == "collision"
            await _dispatch({"type": "account_control", "account": OTHER, "account_index": 1, "state": "paused"}, sink, None)
            assert sink._account_status[1][1] == "paused"
            choices = str(sink._dial_account_response(123, "+123456789"))
            assert ACCOUNT in choices and OTHER not in choices
        finally:
            await backend.close()
    asyncio.run(exercise())


def test_tg_outgoing_namespaced_lifecycle_keeps_wire_call_id_and_request_identity(tmp_path):
    async def exercise():
        backend, _ = multi_backend(tmp_path, ("ios", "telegram"))
        sink = TelegramSink.__new__(TelegramSink)
        sink.ready = True
        sink.config = backend.config
        sink._incoming_routes = {ACCOUNT: "ios", OTHER: "telegram"}
        sink._account_status = {0: (ACCOUNT, "online"), 1: (OTHER, "online")}
        sink._outgoing_pending, sink._call_done, sink._call_modes, sink._call_accounts, sink._recordings = {}, {}, {}, {}, {}
        sink._active_call_id = None
        sink._call_lock, sink._monitor_lock = asyncio.Lock(), asyncio.Lock()
        sink._monitor_input = Writer()
        sink.can_start_calls = lambda: True
        async def noop(*args, **kwargs):
            pass
        async def connect(*args):
            return "connected"
        sink._connect_telegram = connect
        sink._start_playback = lambda *args: None
        sink._stop_playback = noop
        sink.bot = SimpleNamespace(send_message=noop)
        sink.calls = SimpleNamespace(leave_call=noop)
        try:
            task = asyncio.create_task(sink._dial_outgoing(123, 1, "+123456789"))
            await asyncio.sleep(0)
            command = sink._monitor_input.commands[-1]
            request_id = command["request_id"]
            assert command["type"] == "dial_call" and command["account_index"] == 1
            assert sink._active_call_id == "1:" + request_id
            await sink._outgoing_call_event({"account_index": 1, "request_id": request_id, "call_id": "77", "state": "dialing"})
            assert sink._active_call_id == "1:77" and "1:77" in sink._call_done
            await sink._outgoing_call_event({"account_index": 0, "request_id": request_id, "call_id": "77", "state": "ended"})
            assert not sink._call_done["1:77"].is_set()
            await sink._on_telegram_hangup(None, SimpleNamespace(status="ended"))
            command = sink._monitor_input.commands[-1]
            assert command["type"] == "hangup_call" and command["call_id"] == "77"
            assert command["account_index"] == 1 and command["request_id"] == request_id
            await task
            assert sink._active_call_id is None and not sink._call_done and not sink._outgoing_pending
        finally:
            await backend.close()
    asyncio.run(exercise())


def test_delayed_push_respects_busy_device_and_updated_incoming_subscription(tmp_path, monkeypatch):
    async def exercise():
        backend, _ = multi_backend(tmp_path)
        backend.config = dataclasses.replace(backend.config, apns=dataclasses.replace(backend.config.apns, enabled=True))
        sent = []
        async def send(*args, **kwargs):
            sent.append(args)
        backend.provider.send = send
        try:
            event = ringing()
            # Suppress actual scheduling; exercise the final dispatch gate below.
            backend._push = lambda *args, **kwargs: None
            await backend.handle_event(event)
            payload = {**event, "aps": {}}
            registration = dict(backend.devices["one"])
            backend.set_incoming_accounts("one", [OTHER])
            await backend._send_push("one", registration, payload, voip=True)
            assert not sent
            await backend._send_push("one", registration, {**payload, "type": "sms"}, voip=False)
            assert len(sent) == 1  # Disabling calls does not disable SMS.
            await backend.command("two", {"type": "device_busy", "account": ACCOUNT, "call_id": "call-1"})
            import justcall.mobile as mobile_module
            monkeypatch.setattr(mobile_module, "PUSH_ACK_TIMEOUT", 0)
            await backend._push_after_ack("two", backend.devices["two"], payload, voip=True, delivery_id="late", call_key=(0, "call-1"))
            assert len(sent) == 1
        finally:
            await backend.close()
    asyncio.run(exercise())


def test_first_uploaded_and_newly_bound_numbers_default_to_incoming_without_reenabling_old_numbers(tmp_path):
    async def exercise():
        backend, _ = multi_backend(tmp_path)
        backend.devices = {}
        app = web.Application()
        backend.add_routes(app)
        client = TestClient(TestServer(app))
        await client.start_server()
        async def register(accounts):
            response = await client.post("/api/mobile/register", headers=HEADERS, json={"device_id": "phone", "environment": "sandbox", "accounts": accounts})
            assert response.status == 200
            return (await response.json())["incoming_accounts"]
        try:
            assert await register([]) == []
            assert await register([ACCOUNT]) == [ACCOUNT]
            backend.set_incoming_accounts("phone", [])
            assert await register([ACCOUNT, OTHER]) == [OTHER]
            assert await register([ACCOUNT, OTHER]) == [OTHER]
        finally:
            await client.close()
            await backend.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("login_required", [True, False])
def test_telegram_startup_failure_does_not_block_mobile_monitor(tmp_path, monkeypatch, login_required):
    from justcall import daemon
    from justcall.telegram import TelegramLoginRequired
    from justcall.web import WebAdmin
    async def exercise():
        backend, _ = multi_backend(tmp_path, ("telegram", "ios"))
        admin = WebAdmin(backend.config, lambda: None, backend)
        started, fail_now = asyncio.Event(), asyncio.Event()
        processes = []
        class UnavailableTelegram(TelegramSink):
            def __init__(self, config, deliveries):
                self.config, self.ready = config, False
                self._account_status, self._account_balances = {}, {}
                self._call_tasks, self._active_call_id = set(), None
            async def start(self):
                started.set()
                await fail_now.wait()
                raise TelegramLoginRequired("login required") if login_required else ConnectionError("offline")
            async def close(self):
                self.ready = False
        class Monitor:
            def __init__(self):
                self.stdin = Writer()
                self.stdout, self.stderr = asyncio.StreamReader(), asyncio.StreamReader()
                self.returncode = None
                self.stopped = asyncio.Event()
                for index, account in enumerate((ACCOUNT, OTHER)):
                    self.stdout.feed_data(json.dumps({"type": "ready", "account": account, "account_index": index}).encode() + b"\n")
            def terminate(self):
                self.returncode = 0
                self.stdout.feed_eof()
                self.stderr.feed_eof()
                self.stopped.set()
            async def wait(self):
                await self.stopped.wait()
                return self.returncode
        async def launch(*args, **kwargs):
            process = Monitor()
            processes.append(process)
            return process
        monkeypatch.setattr(daemon, "TelegramSink", UnavailableTelegram)
        monkeypatch.setattr(daemon.asyncio, "create_subprocess_exec", launch)
        task = asyncio.create_task(daemon.run(backend.config, backend, admin))
        try:
            await asyncio.wait_for(started.wait(), 1)
            for _ in range(20):
                if backend.accounts[OTHER]["state"] == "online":
                    break
                await asyncio.sleep(0)
            assert processes and backend.accounts[OTHER]["state"] == "online"
            assert admin.telegram_state == "connecting" and not task.done()
            fail_now.set()
            for _ in range(20):
                if admin.telegram_state != "connecting":
                    break
                await asyncio.sleep(0)
            assert admin.telegram_state == ("login_required" if login_required else "failed")
            assert backend.accounts[OTHER]["state"] == "online" and not task.done()
            processes[0].stdout.feed_data(json.dumps({**ringing("ios-after-tg-failed"), "account": OTHER, "account_index": 1}).encode() + b"\n")
            for _ in range(20):
                if (1, "ios-after-tg-failed") in backend.calls:
                    break
                await asyncio.sleep(0)
            assert (1, "ios-after-tg-failed") in backend.calls
            assert not processes[0].stdin.commands
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            await backend.close()
            await admin.close()
    asyncio.run(exercise())


def test_telegram_runtime_failure_and_retry_are_visible_and_do_not_interrupt_calls(tmp_path):
    async def exercise():
        backend, _ = multi_backend(tmp_path, ("telegram", "ios"))
        admin, client, csrf = await logged_in_admin(backend.config, backend)
        reloads = []
        admin._schedule_reload = lambda: reloads.append(True)
        before = backend.config.path.read_bytes()
        try:
            admin.telegram_state = "login_required"
            status = await (await client.get("/api/admin/status")).json()
            assert status["telegram"]["state"] == "login_required" and "去登录" in status["telegram"]["html"]
            assert "Telegram 需要登录" in status["accounts"][0]["html"]
            assert "Telegram 需要登录" not in status["accounts"][1]["html"]
            admin.telegram_state = "failed"
            assert "data-telegram-retry" in await (await client.get("/")).text()
            admin.calls_active = lambda: True
            response = await client.post("/providers/telegram-user/retry", data={"csrf": csrf}, headers={"Accept": "application/json"})
            assert response.status == 409 and not reloads
            assert not admin.reloading and not backend.reloading
            admin.calls_active = lambda: False
            assert (await client.post("/providers/telegram-user/retry", data={})).status == 403
            response = await client.post("/providers/telegram-user/retry", data={"csrf": csrf}, headers={"Accept": "application/json"})
            assert response.status == 200 and reloads == [True]
            assert admin.telegram_state == "connecting" and backend.config.path.read_bytes() == before
        finally:
            await client.close()
            await admin.close()
            await backend.close()
    asyncio.run(exercise())

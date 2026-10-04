import asyncio
from types import SimpleNamespace

from justcall import daemon


def test_bridge_failure_restarts_without_a_web_save(monkeypatch, tmp_path):
    async def exercise():
        attempts = 0
        recovered = asyncio.Event()
        admins = []

        class Admin:
            def __init__(self, *_args):
                self.closed = False
                self.connection_states = []
                admins.append(self)

            def set_account_connection_state(self, state, error_code=""):
                self.connection_states.append((state, error_code))

            async def start(self):
                pass

            async def close(self):
                self.closed = True

        async def run(_config, _mobile=None, _admin=None):
            nonlocal attempts
            attempts += 1
            if attempts < 3:
                raise RuntimeError("monitor exited")
            recovered.set()
            await asyncio.Event().wait()

        monkeypatch.setattr(daemon, "load_config", lambda _: SimpleNamespace(web=SimpleNamespace(enabled=True)))
        monkeypatch.setattr(daemon, "validate_runtime", lambda _: None)
        monkeypatch.setattr(daemon, "WebAdmin", Admin)
        monkeypatch.setattr(daemon, "run", run)
        monkeypatch.setattr(daemon, "BRIDGE_RESTART_DELAY", 0.001)
        task = asyncio.create_task(daemon.serve(tmp_path / "config.toml"))
        try:
            await asyncio.wait_for(recovered.wait(), 1)
            assert attempts == 3
            assert admins[0].connection_states == [("offline", "bridge_stopped")] * 2
            assert all(admin.closed for admin in admins[:-1])
        finally:
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass
        assert all(admin.closed for admin in admins)

    asyncio.run(exercise())


def test_bridge_retry_ends_mobile_calls_and_pending_dials_without_dropping_registration(tmp_path):
    from justcall.mobile import MobileBackend
    from test_mobile import ACCOUNT, configuration, device, ringing

    async def exercise():
        mobile = MobileBackend(configuration(tmp_path))
        other = "+8613800000002"
        mobile.accounts[other] = {"account": other, "account_index": 1, "state": "online"}
        mobile.devices = {"phone": {**device(), "accounts": [ACCOUNT, other]}}
        queue = asyncio.Queue()
        mobile.connections["phone"] = (None, queue)
        await mobile.handle_event(ringing())
        mobile.owners[(0, "call-1")] = "phone"
        mobile.outgoing[(1, "pending-dial")] = "phone"
        await daemon._reset_mobile_bridge(mobile)
        assert not mobile.calls and not mobile.owners and not mobile.outgoing
        assert mobile.devices["phone"]["accounts"] == [ACCOUNT, other]
        assert "phone" in mobile.connections
        events = []
        while not queue.empty():
            events.append(queue.get_nowait())
        ended = [event for event in events if event.get("state") == "ended"]
        assert len(ended) == 2
        assert any(event.get("request_id") == "pending-dial" for event in ended)
        assert all(account["state"] == "offline" for account in mobile.accounts.values())
        mobile.connections.clear()
        await mobile.close()

    asyncio.run(exercise())

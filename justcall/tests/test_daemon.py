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
                admins.append(self)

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
            assert all(admin.closed for admin in admins[:-1])
        finally:
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass
        assert all(admin.closed for admin in admins)

    asyncio.run(exercise())

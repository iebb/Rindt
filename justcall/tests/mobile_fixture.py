#!/usr/bin/env python3
"""Local simulator fixture using the real Jochen mobile routes. No external calls."""
from __future__ import annotations

import argparse
import asyncio
import base64
import dataclasses
import json
import math
import pathlib
import struct
import tempfile
import time

from aiohttp import web

from justcall.config import load_config
from justcall.daemon import DeliveryStore, _NoTelegramSink, _dispatch
from justcall.mobile import MobileBackend

TOKEN = "rindt-simulator-only-pairing-token"


class FixtureMonitor:
    def __init__(self, backend):
        self.backend = backend
        self.commands = []
        self.pending = []
        self.sequence = 100
        self.microphone_bytes = 0

    def is_closing(self):
        return False

    def write(self, raw):
        command = json.loads(raw)
        if command["type"] == "call_audio":
            self.microphone_bytes += len(base64.b64decode(command.get("audio", "")))
        else:
            self.commands.append(command)
            self.pending.append(command)

    async def drain(self):
        while self.pending:
            command = self.pending.pop(0)
            kind = command["type"]
            account = next(value["account"] for value in self.backend.accounts.values() if value["account_index"] == command["account_index"])
            if kind == "dial_call":
                self.sequence += 1
                await self.backend.handle_event({"type": "call", "account_index": command["account_index"], "account": account, "call_id": str(self.sequence), "state": "dialing", "direction": "outgoing", "peer": command["number"], "request_id": command["request_id"]})
            elif kind in {"answer_call", "hangup_call"}:
                key = (command["account_index"], command.get("call_id", ""))
                event = self.backend.calls.get(key)
                if event is None and command.get("request_id"):
                    event = next((event for event in self.backend.calls.values() if event.get("request_id") == command["request_id"]), None)
                if event:
                    await self.backend.handle_event({**event, "state": "connected" if kind == "answer_call" else "ended"})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=18081)
    parser.add_argument("--account", default="+8613800000001")
    args = parser.parse_args()
    temporary = tempfile.TemporaryDirectory(prefix="rindt-jochen-fixture-")
    directory = pathlib.Path(temporary.name)
    country = "86" if args.account.startswith("+86") else "1"
    (directory / "accounts.json").write_text(json.dumps({"accounts": [{
        "e164": args.account, "user_id": args.account,
        "mobile": args.account.removeprefix("+" + country), "country_code": country,
        "accountid": "fixture-account", "http_token": "fixture-http-token",
        "sip_password_enc": "fixture-sip-credential", "device_id": "fixture-original-device",
    }]}))
    (directory / "config.toml").write_text(f'''[jochen]
accounts="accounts.json"
[web]
password="fixture-web-password"
[mobile]
enabled=true
api_token="{TOKEN}"
[notifications]
message_telegram_bot=false
message_telegram_user=false
call_telegram_user=false
call_ios=true
''')
    config = load_config(directory / "config.toml")
    def accounts_saved():
        # The synthetic monitor has no upstream session to restart. Re-read the
        # saved accounts so the real import/register routes can be exercised.
        updated = MobileBackend(config)
        backend.accounts = {number: {**account, "state": "online"} for number, account in updated.accounts.items()}
        backend.reloading = False

    backend = MobileBackend(config, on_accounts_saved=accounts_saved)
    monitor = FixtureMonitor(backend)
    backend.attach_monitor(monitor)
    store = DeliveryStore(config.session.parent / "events.sqlite3")
    sink = _NoTelegramSink()
    for number in range(3):
        store.add_message({"event_id": f"fixture-history-{number}", "account_index": 0, "account": args.account, "sender": "+10086", "text": f"模拟器历史短信 {number + 1}：仅用于本地界面与去重测试。"})
    app = web.Application()
    backend.add_routes(app)

    async def status(request):
        backend._authorize(request)
        return web.json_response({"fixture": True, "account": args.account, "devices": backend.status(), "calls": list(backend.calls.values()), "commands": monitor.commands[-50:], "microphone_bytes": monitor.microphone_bytes})

    async def event(request):
        backend._authorize(request)
        supplied = await request.json()
        kind = supplied.get("type", "call")
        value = {"type": kind, "account_index": 0, "account": args.account, **supplied}
        if kind == "call":
            value.setdefault("call_id", "fixture-incoming-1")
            value.setdefault("state", "ringing")
            value.setdefault("direction", "incoming")
            value.setdefault("peer", "+85255551234")
        if kind == "sms":
            value.setdefault("event_id", f"fixture-sms-{time.time_ns()}")
            value.setdefault("sender", "+10086")
            value.setdefault("text", "本地模拟器短信；未发送真实 APNs。")
        await _dispatch(value, sink, store, mobile=backend)
        return web.json_response({"ok": True, "event": value})

    async def pcm(request):
        backend._authorize(request)
        value = await request.json()
        call_id = str(value.get("call_id", "fixture-incoming-1"))
        seconds = max(0.02, min(float(value.get("seconds", 1)), 10))
        frequency = max(100, min(float(value.get("frequency", 440)), 2000))
        started = asyncio.get_running_loop().time()
        for frame_index in range(round(seconds * 50)):
            audio = b"".join(struct.pack("<h", int(5000 * math.sin(2 * math.pi * frequency * (frame_index * 160 + n) / 8000))) for n in range(160))
            await backend.handle_event({"type": "call_audio", "account_index": 0, "account": args.account, "call_id": call_id, "sample_rate": 8000, "audio": base64.b64encode(audio).decode()})
            await asyncio.sleep(max(0, started + (frame_index + 1) * 0.02 - asyncio.get_running_loop().time()))
        return web.json_response({"ok": True, "seconds": seconds, "microphone_bytes": monitor.microphone_bytes})

    async def startup(_app):
        await backend.start()
        await backend.handle_event({"type": "ready", "account_index": 0, "account": args.account})
        print(f"Fixture: http://127.0.0.1:{args.port}; account={args.account}; token={TOKEN}", flush=True)

    async def cleanup(_app):
        await backend.close()
        store.close()
        temporary.cleanup()

    app.add_routes([web.get("/__fixture/status", status), web.post("/__fixture/event", event), web.post("/__fixture/pcm", pcm)])
    app.on_startup.append(startup)
    app.on_shutdown.append(cleanup)
    web.run_app(app, host="127.0.0.1", port=args.port, print=None)


if __name__ == "__main__":
    main()

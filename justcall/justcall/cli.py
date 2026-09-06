from __future__ import annotations

import argparse
import asyncio
import logging
import pathlib

from telethon import TelegramClient

from .config import load_config, validate_telegram
from .daemon import serve
from .service import install, status, uninstall


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(prog="justcall")
    result.add_argument("--config", default="config.toml")
    result.add_argument("command", choices=("login", "run", "install", "uninstall", "status"))
    return result


async def login(config_path: str) -> None:
    config = load_config(config_path)
    validate_telegram(config)
    config.session.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    client = TelegramClient(str(config.session), config.api_id, config.api_key)
    await client.start()
    me = await client.get_me()
    print(f"Telegram session saved for user ID {me.id} at {config.session}.session")
    await client.disconnect()


def main() -> None:
    args = parser().parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    config_path = pathlib.Path(args.config).expanduser().resolve()
    if args.command == "login":
        asyncio.run(login(str(config_path)))
    elif args.command == "run":
        asyncio.run(serve(config_path))
    elif args.command == "install":
        install(config_path)
    elif args.command == "uninstall":
        uninstall()
    else:
        raise SystemExit(status())

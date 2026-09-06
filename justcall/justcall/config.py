from __future__ import annotations

import dataclasses
import pathlib
import tomllib


@dataclasses.dataclass(frozen=True)
class Config:
    path: pathlib.Path
    api_key: str
    api_id: int
    bot_token: str
    target_user_id: int
    allowed_user_ids: tuple[int, ...]
    session: pathlib.Path
    accounts: pathlib.Path
    monitor: pathlib.Path
    ca: pathlib.Path
    record_after_seconds: int


def _resolved(base: pathlib.Path, value: str) -> pathlib.Path:
    path = pathlib.Path(value).expanduser()
    return path if path.is_absolute() else (base / path).resolve()


def load_config(path: str | pathlib.Path) -> Config:
    config_path = pathlib.Path(path).expanduser().resolve()
    with config_path.open("rb") as source:
        raw = tomllib.load(source)

    telegram = raw.get("telegram", raw)
    service = raw.get("justcall", {})
    base = config_path.parent
    api_key = str(telegram.get("api_key", "")).strip()
    api_id = int(telegram.get("api_id", 0))
    bot_token = str(telegram.get("bot_token", "")).strip()
    target_user_id = int(telegram.get("target_user_id", 0))
    configured_user_ids = telegram.get("allowed_user_ids", [])
    allowed_user_ids = tuple(dict.fromkeys(int(value) for value in configured_user_ids))
    if not allowed_user_ids and target_user_id > 0:
        allowed_user_ids = (target_user_id,)
    record_after_seconds = int(service.get("record_after_seconds", 20))
    if not api_key or api_id <= 0 or not bot_token:
        raise ValueError("telegram api_key, api_id, and bot_token are required")

    return Config(
        path=config_path,
        api_key=api_key,
        api_id=api_id,
        bot_token=bot_token,
        target_user_id=target_user_id,
        allowed_user_ids=allowed_user_ids,
        session=_resolved(base, str(telegram.get("session", ".local/telegram"))),
        accounts=_resolved(base, str(service.get("accounts", ".local/accounts.json"))),
        monitor=_resolved(base, str(service.get("monitor", "bin/justcall-monitor"))),
        ca=_resolved(base, str(service.get("ca", "certs/juphoon-ca.pem"))),
        record_after_seconds=record_after_seconds,
    )


def validate_runtime(config: Config) -> None:
    if config.target_user_id <= 0:
        raise ValueError("telegram target_user_id must be a positive user ID")
    if not config.allowed_user_ids or any(user_id <= 0 for user_id in config.allowed_user_ids):
        raise ValueError("telegram allowed_user_ids must contain positive user IDs")
    if config.record_after_seconds <= 0:
        raise ValueError("justcall record_after_seconds must be positive")
    if not config.accounts.is_file():
        raise ValueError(f"accounts export not found: {config.accounts}")
    if not config.monitor.is_file():
        raise ValueError(f"monitor binary not found: {config.monitor}")
    if not config.ca.is_file():
        raise ValueError(f"Router CA not found: {config.ca}")

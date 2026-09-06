from __future__ import annotations

import dataclasses
import json
import os
import pathlib
import secrets
import tempfile
import tomllib


@dataclasses.dataclass(frozen=True)
class WebConfig:
    enabled: bool
    host: str
    port: int
    password: str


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
    verbose: bool
    web: WebConfig


def _resolved(base: pathlib.Path, value: str) -> pathlib.Path:
    path = pathlib.Path(value).expanduser()
    return path if path.is_absolute() else (base / path).resolve()


def load_config(path: str | pathlib.Path) -> Config:
    config_path = pathlib.Path(path).expanduser().resolve()
    with config_path.open("rb") as source:
        raw = tomllib.load(source)

    telegram = raw.get("telegram", raw)
    service = raw.get("justcall", {})
    web = raw.get("web", {})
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
    config = Config(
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
        verbose=bool(service.get("verbose", False)),
        web=WebConfig(
            enabled=bool(web.get("enabled", True)),
            host=str(web.get("host", "127.0.0.1")).strip(),
            port=int(web.get("port", 8080)),
            password=str(web.get("password", "")).strip(),
        ),
    )
    if not config.web.password:
        config = dataclasses.replace(
            config,
            web=dataclasses.replace(config.web, password=secrets.token_urlsafe(18)),
        )
        save_config(config)
    return config


def validate_runtime(config: Config) -> None:
    validate_telegram(config)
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
    if config.web.enabled:
        if not config.web.host:
            raise ValueError("web host is required")
        if not 1 <= config.web.port <= 65535:
            raise ValueError("web port must be between 1 and 65535")
        if len(config.web.password) < 10:
            raise ValueError("web password must contain at least 10 characters")


def validate_telegram(config: Config) -> None:
    if not config.api_key or config.api_id <= 0 or not config.bot_token:
        raise ValueError("telegram api_key, api_id, and bot_token are required")


def save_config(config: Config) -> None:
    """Write the complete configuration atomically with owner-only permissions."""
    base = config.path.parent
    allowed = ", ".join(str(value) for value in config.allowed_user_ids)
    content = f"""[telegram]
api_key = {_toml_string(config.api_key)}
api_id = {config.api_id}
bot_token = {_toml_string(config.bot_token)}
target_user_id = {config.target_user_id}
allowed_user_ids = [{allowed}]
session = {_toml_string(_config_path(base, config.session))}

[justcall]
accounts = {_toml_string(_config_path(base, config.accounts))}
monitor = {_toml_string(_config_path(base, config.monitor))}
ca = {_toml_string(_config_path(base, config.ca))}
record_after_seconds = {config.record_after_seconds}
verbose = {str(config.verbose).lower()}

[web]
enabled = {str(config.web.enabled).lower()}
host = {_toml_string(config.web.host)}
port = {config.web.port}
password = {_toml_string(config.web.password)}
"""
    config.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary_name = ""
    try:
        with tempfile.NamedTemporaryFile(
            "w", encoding="utf-8", dir=config.path.parent, delete=False
        ) as temporary:
            temporary_name = temporary.name
            os.chmod(temporary_name, 0o600)
            temporary.write(content)
            temporary.flush()
            os.fsync(temporary.fileno())
        os.replace(temporary_name, config.path)
    finally:
        if temporary_name:
            pathlib.Path(temporary_name).unlink(missing_ok=True)


def _toml_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def _config_path(base: pathlib.Path, path: pathlib.Path) -> str:
    try:
        return str(path.relative_to(base))
    except ValueError:
        return str(path)

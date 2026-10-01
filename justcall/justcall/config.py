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
class BarkConfig:
    server_url: str
    device_key: str
    group: str
    sound: str
    level: str
    continuous_call: bool


@dataclasses.dataclass(frozen=True)
class NotificationRules:
    message_telegram_bot: bool
    message_telegram_user: bool
    message_bark: bool
    call_telegram_user: bool
    call_bark: bool
    record_unanswered: bool
    record_after_seconds: int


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
    verbose: bool
    web: WebConfig
    bark: BarkConfig
    notifications: NotificationRules
    keepalive_interval_seconds: int = 30
    keepalive_timeout_seconds: int = 15


def _resolved(base: pathlib.Path, value: str) -> pathlib.Path:
    path = pathlib.Path(value).expanduser()
    return path if path.is_absolute() else (base / path).resolve()


def load_config(path: str | pathlib.Path) -> Config:
    config_path = pathlib.Path(path).expanduser().resolve()
    with config_path.open("rb") as source:
        raw = tomllib.load(source)

    telegram = raw.get("telegram", raw)
    service = raw.get("jochen", raw.get("justcall", {}))
    web = raw.get("web", {})
    bark = raw.get("bark", {})
    notifications = raw.get("notifications", {})
    base = config_path.parent
    api_key = str(telegram.get("api_key", "")).strip()
    api_id = int(telegram.get("api_id", 0))
    bot_token = str(telegram.get("bot_token", "")).strip()
    target_user_id = int(telegram.get("target_user_id", 0))
    configured_user_ids = telegram.get("allowed_user_ids", [])
    allowed_user_ids = tuple(dict.fromkeys(int(value) for value in configured_user_ids))
    if not allowed_user_ids and target_user_id > 0:
        allowed_user_ids = (target_user_id,)
    record_after_seconds = int(
        notifications.get("record_after_seconds", service.get("record_after_seconds", 20))
    )
    config = Config(
        path=config_path,
        api_key=api_key,
        api_id=api_id,
        bot_token=bot_token,
        target_user_id=target_user_id,
        allowed_user_ids=allowed_user_ids,
        session=_resolved(base, str(telegram.get("session", ".local/telegram"))),
        accounts=_resolved(base, str(service.get("accounts", ".local/accounts.json"))),
        monitor=_resolved(base, str(service.get("monitor", "bin/jochen-monitor"))),
        ca=_resolved(base, str(service.get("ca", "certs/juphoon-ca.pem"))),
        verbose=bool(service.get("verbose", False)),
        keepalive_interval_seconds=int(service.get("keepalive_interval_seconds", 30)),
        keepalive_timeout_seconds=int(service.get("keepalive_timeout_seconds", 15)),
        web=WebConfig(
            enabled=bool(web.get("enabled", True)),
            host=str(web.get("host", "127.0.0.1")).strip(),
            port=int(web.get("port", 8080)),
            password=str(web.get("password", "")).strip(),
        ),
        bark=BarkConfig(
            server_url=str(bark.get("server_url", "https://api.day.app")).strip(),
            device_key=str(bark.get("device_key", "")).strip(),
            group=str(bark.get("group", "Jochen")).strip(),
            sound=str(bark.get("sound", "")).strip(),
            level=str(bark.get("level", "active")).strip(),
            continuous_call=bool(bark.get("continuous_call", False)),
        ),
        notifications=NotificationRules(
            message_telegram_bot=bool(
                notifications.get("message_telegram_bot", True)
            ),
            message_telegram_user=bool(
                notifications.get("message_telegram_user", False)
            ),
            message_bark=bool(
                notifications.get(
                    "message_bark",
                    bool(bark.get("enabled", False)) and bool(bark.get("notify_sms", True)),
                )
            ),
            call_telegram_user=bool(notifications.get("call_telegram_user", True)),
            call_bark=bool(
                notifications.get(
                    "call_bark",
                    bool(bark.get("enabled", False)) and bool(bark.get("notify_calls", True)),
                )
            ),
            record_unanswered=bool(notifications.get("record_unanswered", True)),
            record_after_seconds=record_after_seconds,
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
    if config.keepalive_interval_seconds < 1 or config.keepalive_timeout_seconds < 1:
        raise ValueError("jochen keepalive interval and timeout must be positive")
    if config.target_user_id <= 0:
        raise ValueError("telegram target_user_id must be a positive user ID")
    if not config.allowed_user_ids or any(user_id <= 0 for user_id in config.allowed_user_ids):
        raise ValueError("telegram allowed_user_ids must contain positive user IDs")
    if config.notifications.record_after_seconds <= 0:
        raise ValueError("jochen record_after_seconds must be positive")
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
    validate_bark(
        config.bark,
        enabled=config.notifications.message_bark or config.notifications.call_bark,
    )


def validate_telegram(config: Config) -> None:
    if not config.api_key or config.api_id <= 0 or not config.bot_token:
        raise ValueError("telegram api_key, api_id, and bot_token are required")


def validate_bark(
    config: BarkConfig, *, enabled: bool = False, require_key: bool = False
) -> None:
    if not enabled and not require_key:
        return
    if not config.device_key:
        raise ValueError("bark device_key is required")
    if not config.server_url.startswith(("https://", "http://")):
        raise ValueError("bark server_url must use http or https")
    if config.level not in {"active", "critical", "timeSensitive", "passive"}:
        raise ValueError("bark level is invalid")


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

[jochen]
accounts = {_toml_string(_config_path(base, config.accounts))}
monitor = {_toml_string(_config_path(base, config.monitor))}
ca = {_toml_string(_config_path(base, config.ca))}
verbose = {str(config.verbose).lower()}
keepalive_interval_seconds = {config.keepalive_interval_seconds}
keepalive_timeout_seconds = {config.keepalive_timeout_seconds}

[web]
enabled = {str(config.web.enabled).lower()}
host = {_toml_string(config.web.host)}
port = {config.web.port}
password = {_toml_string(config.web.password)}

[bark]
server_url = {_toml_string(config.bark.server_url)}
device_key = {_toml_string(config.bark.device_key)}
group = {_toml_string(config.bark.group)}
sound = {_toml_string(config.bark.sound)}
level = {_toml_string(config.bark.level)}
continuous_call = {str(config.bark.continuous_call).lower()}

[notifications]
message_telegram_bot = {str(config.notifications.message_telegram_bot).lower()}
message_telegram_user = {str(config.notifications.message_telegram_user).lower()}
message_bark = {str(config.notifications.message_bark).lower()}
call_telegram_user = {str(config.notifications.call_telegram_user).lower()}
call_bark = {str(config.notifications.call_bark).lower()}
record_unanswered = {str(config.notifications.record_unanswered).lower()}
record_after_seconds = {config.notifications.record_after_seconds}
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

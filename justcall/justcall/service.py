from __future__ import annotations

import os
import pathlib
import subprocess
import sys


UNIT_NAME = "jochen.service"
UNIT_PATH = pathlib.Path(f"/etc/systemd/system/{UNIT_NAME}")
LEGACY_UNIT_NAME = "justcall.service"
MONITOR_UNIT_NAMES = ("jochen-monitor.service", "justcall-monitor.service")


def install(config_path: pathlib.Path) -> None:
    _require_root()
    # Stop the pre-login listener before the Telegram daemon starts its own monitor.
    for monitor_unit_name in MONITOR_UNIT_NAMES:
        _disable_optional(monitor_unit_name)
    _disable_optional(LEGACY_UNIT_NAME)
    working_directory = config_path.parent
    session_directory = config_path.parent / ".local"
    session_directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    unit = f"""[Unit]
Description=Jochen Telegram forwarding service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory={working_directory}
ExecStart={_command(config_path)}
Restart=always
RestartSec=5
UMask=0077
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
"""
    UNIT_PATH.write_text(unit, encoding="utf-8")
    os.chmod(UNIT_PATH, 0o644)
    subprocess.run(["systemctl", "daemon-reload"], check=True)
    subprocess.run(["systemctl", "enable", "--now", UNIT_NAME], check=True)


def uninstall() -> None:
    _require_root()
    subprocess.run(["systemctl", "disable", "--now", UNIT_NAME], check=False)
    UNIT_PATH.unlink(missing_ok=True)
    subprocess.run(["systemctl", "daemon-reload"], check=True)


def status() -> int:
    return subprocess.run(["systemctl", "status", UNIT_NAME, "--no-pager"]).returncode


def _require_root() -> None:
    if os.geteuid() != 0:
        raise PermissionError("service installation requires root")


def _disable_optional(unit_name: str) -> None:
    subprocess.run(
        ["systemctl", "disable", "--now", unit_name],
        check=False,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def _command(config_path: pathlib.Path) -> str:
    if getattr(sys, "frozen", False):
        return f"{sys.executable} --config {config_path} run"
    return f"{sys.executable} -m justcall --config {config_path} run"

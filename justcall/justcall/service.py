from __future__ import annotations

import os
import pathlib
import subprocess
import sys


UNIT_PATH = pathlib.Path("/etc/systemd/system/justcall.service")


def install(config_path: pathlib.Path) -> None:
    _require_root()
    # Stop the pre-login listener before the Telegram daemon starts its own monitor.
    subprocess.run(["systemctl", "disable", "--now", "justcall-monitor.service"], check=False)
    working_directory = config_path.parent
    session_directory = config_path.parent / ".local"
    session_directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    unit = f"""[Unit]
Description=JustCall Telegram forwarding service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory={working_directory}
ExecStart={sys.executable} -m justcall --config {config_path} run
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
    subprocess.run(["systemctl", "enable", "--now", "justcall.service"], check=True)


def uninstall() -> None:
    _require_root()
    subprocess.run(["systemctl", "disable", "--now", "justcall.service"], check=False)
    UNIT_PATH.unlink(missing_ok=True)
    subprocess.run(["systemctl", "daemon-reload"], check=True)


def status() -> int:
    return subprocess.run(["systemctl", "status", "justcall.service", "--no-pager"]).returncode


def _require_root() -> None:
    if os.geteuid() != 0:
        raise PermissionError("service installation requires root")

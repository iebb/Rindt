import pathlib
import sys

from justcall import service


def test_source_install_command_uses_python_module(monkeypatch) -> None:
    monkeypatch.delattr(sys, "frozen", raising=False)
    command = service._command(pathlib.Path("/opt/jochen/config.toml"))
    assert command == f"{sys.executable} -m justcall --config /opt/jochen/config.toml run"


def test_frozen_install_command_runs_executable_directly(monkeypatch) -> None:
    monkeypatch.setattr(sys, "frozen", True, raising=False)
    command = service._command(pathlib.Path("/opt/jochen/config.toml"))
    assert command == f"{sys.executable} --config /opt/jochen/config.toml run"

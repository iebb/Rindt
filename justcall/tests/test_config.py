import pathlib

from justcall.config import load_config


def test_load_config_resolves_relative_paths(tmp_path: pathlib.Path) -> None:
    config_path = tmp_path / "config.toml"
    config_path.write_text(
        """[telegram]
api_key = "hash"
api_id = 123
bot_token = "bot-token"
target_user_id = 456

[justcall]
accounts = "accounts.json"
monitor = "monitor"
ca = "ca.pem"
""",
        encoding="utf-8",
    )
    config = load_config(config_path)
    assert config.target_user_id == 456
    assert config.allowed_user_ids == (456,)
    assert config.accounts == tmp_path / "accounts.json"
    assert config.record_after_seconds == 20

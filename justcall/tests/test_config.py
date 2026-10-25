import pathlib
import stat

from justcall.config import load_config, save_config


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
    assert config.notifications.record_after_seconds == 20
    assert config.keepalive_interval_seconds == 30
    assert config.keepalive_timeout_seconds == 15
    assert config.web.enabled is True
    assert config.web.host == "127.0.0.1"
    assert config.web.port == 8080
    assert len(config.web.password) >= 10
    assert config.bark.server_url == "https://api.day.app"
    assert config.notifications.message_telegram_bot is True
    assert config.notifications.message_telegram_user is False
    assert config.notifications.message_bark is False
    assert config.notifications.call_telegram_user is True
    assert config.notifications.call_bark is False
    assert config.notifications.record_unanswered is True
    assert stat.S_IMODE(config_path.stat().st_mode) == 0o600

    reloaded = load_config(config_path)
    assert reloaded.web.password == config.web.password
    assert f'password = "{config.web.password}"' in config_path.read_text(encoding="utf-8")
    assert "[jochen]" in config_path.read_text(encoding="utf-8")


def test_keepalive_settings_survive_config_save(tmp_path):
    path = tmp_path / "config.toml"
    path.write_text('[jochen]\nkeepalive_interval_seconds = 45\nkeepalive_timeout_seconds = 20\n[web]\npassword = "synthetic-password"\n')
    config = load_config(path)
    save_config(config)
    reloaded = load_config(path)
    assert reloaded.keepalive_interval_seconds == 45
    assert reloaded.keepalive_timeout_seconds == 20


def test_mobile_and_apns_settings_round_trip(tmp_path):
    path = tmp_path / "config.toml"
    path.write_text('''[web]
password="synthetic-password"
[mobile]
enabled=true
api_token="synthetic-pairing-token-123456"
devices="devices.json"
[apns]
enabled=true
team_id="TEAM"
key_id="KEY"
bundle_id="com.example.rindt"
key_path="keys/key.p8"
[notifications]
call_telegram_user=false
call_ios=true
''')
    config = load_config(path)
    save_config(config)
    reloaded = load_config(path)
    assert reloaded.mobile == config.mobile
    assert reloaded.apns == config.apns
    assert reloaded.apns.key_path == tmp_path / "keys/key.p8"
    assert reloaded.notifications.call_ios
    assert not reloaded.notifications.call_telegram_user


def test_bundled_certificate_settings_round_trip(tmp_path):
    path = tmp_path / 'config.toml'
    path.write_text('[web]\npassword="synthetic-password"\n[apns]\nenabled=true\ncertificate_path="certs/app.pem"\n')
    config = load_config(path)
    assert config.apns.authentication_method == 'certificate'
    assert config.apns.bundle_id == 'eu.badasstemple.juice'
    assert config.apns.certificate_path == tmp_path / 'certs/app.pem'
    save_config(config)
    assert load_config(path).apns == config.apns


def test_existing_token_config_keeps_original_bundle_default(tmp_path):
    path = tmp_path / 'config.toml'
    path.write_text('[web]\npassword="synthetic-password"\n[apns]\nenabled=true\nteam_id="TEAM"\nkey_id="KEY"\n')
    config = load_config(path)
    assert config.apns.authentication_method == 'token'
    assert config.apns.bundle_id == 'pm.sox.rin'
    save_config(config)
    assert load_config(path).apns == config.apns


def test_default_push_identity_is_embedded_and_round_trips(tmp_path):
    path = tmp_path / 'config.toml'
    path.write_text('[web]\npassword="synthetic-password"\n[apns]\nenabled=true\n')
    config = load_config(path)
    assert config.apns.certificate_path is None
    assert config.apns.authentication_method == 'certificate'
    save_config(config)
    assert 'certificate_path = ""' in path.read_text()
    assert load_config(path).apns == config.apns

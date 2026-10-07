"""Per-number incoming destinations with the existing global default."""

from .accounts import account_key, load_configured_account_document


def effective_incoming_route(config, account: dict) -> str:
    selected = account.get("incoming_route", "default")
    if selected != "default":
        return selected
    if config.notifications.call_ios:
        return "ios"
    if config.notifications.call_telegram_user:
        return "telegram"
    return "none"


def configured_routes(config) -> dict[str, str]:
    try:
        _, accounts = load_configured_account_document(config.accounts)
    except ValueError:
        return {}  # The web settings remain available to repair the account file.
    return {account_key(account): effective_incoming_route(config, account) for account in accounts}


def validate_account_routes(config, accounts: list[dict]) -> None:
    from .config import validate_telegram
    routes = {account.get("incoming_route", "default") for account in accounts}
    if "ios" in routes and not config.mobile.enabled:
        raise ValueError("请先在 iOS 接入中允许 Rindt 连接")
    if "telegram" in routes:
        validate_telegram(config)
        if config.target_user_id <= 0 or not config.allowed_user_ids:
            raise ValueError("请先在设置中配置 Telegram 接听账号")

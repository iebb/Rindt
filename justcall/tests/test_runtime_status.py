import json

from justcall.runtime_status import initial_account_state, merge_account_event, public_account_state

ACCOUNT = "+8613800000001"


def test_expired_authentication_stays_paused_until_explicit_restore():
    state = initial_account_state({"mobile": "13800000001", "country_code": "86"}, 0)
    accounts = {ACCOUNT: state}
    def apply(kind, **fields):
        return merge_account_event(accounts, {"type": kind, "account": ACCOUNT, **fields})
    apply("status", state="connecting")
    assert state["state"] == "connecting"
    apply("auth", state="expired", error_code="authentication_expired")
    assert state["auth_expired"] is True and state["state"] == "paused"
    for kind, fields in (("ready", {}), ("auth", {"state": "unknown"}), ("auth", {"state": "valid"}), ("status", {"state": "reconnecting"})):
        apply(kind, **fields)
        assert state["state"] == "paused" and state["auth_expired"] is True
    apply("account_control", state="resuming")
    assert state["auth_expired"] is False
    apply("auth", state="valid")
    assert state["auth_expired"] is False
    apply("status", state="failed", error_code="connection_failed", error="private provider details")
    assert state["state"] == "failed" and state["auth_expired"] is False
    assert "private provider details" not in json.dumps(public_account_state(state))
    apply("status", state="reconnecting")
    assert state["state"] == "reconnecting" and state["error_code"] == ""
    apply("ready")
    assert state["state"] == "online" and "error" not in public_account_state(state)
    apply("status", error="legacy timeout")
    assert state["state"] == "failed" and state["auth_expired"] is False
    assert merge_account_event(accounts, {"type": "auth", "account": "+19999999", "state": "expired"}) is None

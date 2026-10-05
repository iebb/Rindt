import pytest

from justcall.accounts import load_account_document_from_value, merge_account_document


def test_duplicate_numbers_rejected_and_credential_upload_preserves_routes():
    original = {"mobile": "13800000001", "country_code": "86", "incoming_route": "telegram"}
    same = {**original, "e164": "8613800000001"}
    with pytest.raises(ValueError, match="重复"):
        load_account_document_from_value({"accounts": [original, same]})
    with pytest.raises(ValueError, match="重复"):
        load_account_document_from_value([original, same])
    assert load_account_document_from_value({"accounts": []}, allow_empty=True)[1] == []
    for update in ({"http_token": "new"}, {"http_token": "new", "incoming_route": "ios"}):
        merged = merge_account_document({"accounts": [original]}, [{"mobile": original["mobile"], "country_code": "86", **update}], preserve_display_metadata=True)
        assert merged["accounts"][0]["incoming_route"] == "telegram"


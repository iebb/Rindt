import asyncio
import base64
import dataclasses
import json

import httpx
import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

from justcall.apns import APNsError, APNsProvider
from justcall.config import APNsConfig


def decode(value):
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def test_apns_uses_signed_jwt_and_device_environment(tmp_path):
    async def exercise():
        key = ec.generate_private_key(ec.SECP256R1())
        path = tmp_path / "test.p8"
        path.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
        provider = APNsProvider(APNsConfig(True, "TEAM", "KEY", "com.example.rindt", path))
        provider.start()
        requests = []

        def receive(request):
            requests.append(request)
            return httpx.Response(200)

        for env, host in (("sandbox", "api.sandbox.push.apple.com"), ("production", "api.push.apple.com")):
            provider._clients[env] = httpx.AsyncClient(base_url=f"https://{host}", transport=httpx.MockTransport(receive))
        try:
            await provider.send("ab" * 32, "sandbox", {"aps": {}, "type": "call"}, voip=True)
            await provider.send("cd" * 32, "production", {"aps": {"alert": "SMS"}}, voip=False)
            assert requests[0].url.host == "api.sandbox.push.apple.com"
            assert requests[1].url.host == "api.push.apple.com"
            assert requests[0].headers["apns-topic"] == "com.example.rindt.voip"
            assert requests[0].headers["apns-push-type"] == "voip"
            assert requests[0].headers["apns-expiration"] == "0"
            assert requests[1].headers["apns-topic"] == "com.example.rindt"
            assert requests[1].headers["apns-push-type"] == "alert"
            token = requests[0].headers["authorization"].split()[1]
            header, body, signature = token.split(".")
            assert json.loads(decode(header)) == {"alg": "ES256", "kid": "KEY"}
            assert json.loads(decode(body))["iss"] == "TEAM"
            raw = decode(signature)
            key.public_key().verify(encode_dss_signature(int.from_bytes(raw[:32]), int.from_bytes(raw[32:])), f"{header}.{body}".encode(), ec.ECDSA(hashes.SHA256()))
            assert requests[1].headers["authorization"] == requests[0].headers["authorization"]
        finally:
            await provider.close()
    asyncio.run(exercise())


def test_apns_rejection_does_not_include_device_token(tmp_path):
    async def exercise():
        provider = APNsProvider(APNsConfig(enabled=True, authentication="token"))
        provider._token = "fake"
        import time
        provider._issued_at = int(time.time())
        provider._clients["production"] = httpx.AsyncClient(base_url="https://api.push.apple.com", transport=httpx.MockTransport(lambda _: httpx.Response(410, json={"reason": "Unregistered"})))
        try:
            with pytest.raises(APNsError, match="Unregistered") as caught:
                await provider.send("secret-device-token", "production", {"aps": {}}, voip=True)
            assert "secret-device-token" not in str(caught.value)
        finally:
            await provider.close()
    asyncio.run(exercise())


def make_certificate(path, *, bundle_id="eu.badasstemple.juice", expired=False, matching_key=True):
    from datetime import datetime, timedelta, timezone
    from cryptography import x509
    from cryptography.hazmat.primitives.asymmetric import rsa
    from cryptography.x509.oid import NameOID

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = x509.Name([x509.NameAttribute(NameOID.USER_ID, bundle_id),
                         x509.NameAttribute(NameOID.COMMON_NAME, "Synthetic APNs test certificate")])
    now = datetime.now(timezone.utc)
    certificate = (x509.CertificateBuilder().subject_name(subject).issuer_name(subject)
                   .public_key(key.public_key()).serial_number(x509.random_serial_number())
                   .not_valid_before(now - timedelta(days=2))
                   .not_valid_after(now + timedelta(days=-1 if expired else 2))
                   .sign(key, hashes.SHA256()))
    if not matching_key:
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    path.write_bytes(certificate.public_bytes(serialization.Encoding.PEM)
                     + key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    return path


def test_certificate_auth_preserves_tls_verification_and_uses_both_topics(tmp_path, monkeypatch):
    import ssl
    async def exercise():
        provider = APNsProvider(APNsConfig(enabled=True, certificate_path=make_certificate(tmp_path / "apns.pem")))
        provider.start()
        assert provider._tls.verify_mode == ssl.CERT_REQUIRED
        assert provider._tls.check_hostname
        requests, connections = [], []
        real_client = httpx.AsyncClient

        def receive(request):
            requests.append(request)
            return httpx.Response(200)

        def create_client(**kwargs):
            connections.append(kwargs)
            return real_client(**kwargs, transport=httpx.MockTransport(receive))

        monkeypatch.setattr(httpx, "AsyncClient", create_client)
        try:
            for env in ["sandbox", "production"]:
                await provider.send("00" * 32, env, {"aps": {"alert": "test"}}, voip=False)
                await provider.send("00" * 32, env, {"aps": {}}, voip=True)
            assert [c["base_url"] for c in connections] == ["https://api.sandbox.push.apple.com", "https://api.push.apple.com"]
            assert all(c["verify"] is provider._tls and c["http2"] for c in connections)
            assert all("authorization" not in request.headers for request in requests)
            assert [r.headers["apns-topic"] for r in requests] == ["eu.badasstemple.juice", "eu.badasstemple.juice.voip"] * 2
            assert requests[1].headers["apns-push-type"] == "voip"
            assert requests[1].headers["apns-expiration"] == "0"
            with pytest.raises(ValueError, match="unknown APNs environment"):
                await provider.send("00" * 32, "unknown", {}, voip=False)
        finally:
            await provider.close()
    asyncio.run(exercise())


@pytest.mark.parametrize("options,reason", [
    ({"bundle_id": "com.example.other"}, "does not match bundle_id"),
    ({"expired": True}, "expired"),
    ({"matching_key": False}, "private key do not match"),
])
def test_certificate_rejects_wrong_app_expiry_and_mismatched_key(tmp_path, options, reason):
    from justcall.config import validate_apns
    config = APNsConfig(enabled=True, certificate_path=make_certificate(tmp_path / "apns.pem", **options))
    with pytest.raises(ValueError, match=reason):
        validate_apns(config)

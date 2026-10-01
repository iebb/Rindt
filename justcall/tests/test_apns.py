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
        provider = APNsProvider(APNsConfig(enabled=True))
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

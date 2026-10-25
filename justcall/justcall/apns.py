from __future__ import annotations

import base64
import json
import ssl
import tempfile
import time
from typing import Any

import certifi
import httpx
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

from .config import APNsConfig, apns_certificate_material, validate_apns


def _base64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).rstrip(b"=").decode("ascii")


class APNsError(RuntimeError):
    def __init__(self, status: int, reason: str) -> None:
        super().__init__(f"APNs rejected notification ({status}: {reason})")
        self.status = status
        self.reason = reason


class APNsProvider:
    """App-scoped TLS certificate or signing key, with separate APNs environments."""

    def __init__(self, config: APNsConfig) -> None:
        self.config = config
        self._key: ec.EllipticCurvePrivateKey | None = None
        self._token = ""
        self._issued_at = 0
        self._clients: dict[str, httpx.AsyncClient] = {}
        self._tls: ssl.SSLContext | None = None

    def start(self) -> None:
        if not self.config.enabled:
            return
        validate_apns(self.config)
        if self.config.authentication_method == "certificate":
            context = ssl.create_default_context(cafile=certifi.where())
            # OpenSSL loads client identities from a filename. The default PEM
            # lives inside the executable; this private temporary file exists
            # only while the SSL context is initialized, then is removed.
            with tempfile.NamedTemporaryFile() as identity:
                identity.write(apns_certificate_material(self.config))
                identity.flush()
                context.load_cert_chain(identity.name)
            self._tls = context
            return
        key = serialization.load_pem_private_key(self.config.key_path.read_bytes(), password=None)
        if not isinstance(key, ec.EllipticCurvePrivateKey) or not isinstance(key.curve, ec.SECP256R1):
            raise ValueError("APNs requires an ES256 P-256 signing key")
        self._key = key

    def _authorization(self) -> str:
        now = int(time.time())
        if not self._token or now - self._issued_at >= 50 * 60 or now < self._issued_at:
            if self._key is None:
                raise RuntimeError("APNs signing key is unavailable")
            header = _base64url(json.dumps({"alg": "ES256", "kid": self.config.key_id}, separators=(",", ":")).encode())
            claims = _base64url(json.dumps({"iss": self.config.team_id, "iat": now}, separators=(",", ":")).encode())
            content = f"{header}.{claims}"
            signature = self._key.sign(content.encode("ascii"), ec.ECDSA(hashes.SHA256()))
            r, s = decode_dss_signature(signature)
            self._token = f"{content}.{_base64url(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}"
            self._issued_at = now
        return f"bearer {self._token}"

    async def send(self, token: str, environment: str, payload: dict[str, Any], *, voip: bool) -> None:
        if not self.config.enabled:
            return
        if environment not in {"sandbox", "production"}:
            raise ValueError("unknown APNs environment")
        certificate_auth = self.config.authentication_method == "certificate"
        if certificate_auth and self._tls is None:
            raise RuntimeError("APNs client certificate is unavailable")
        client = self._clients.get(environment)
        if client is None:
            host = "api.sandbox.push.apple.com" if environment == "sandbox" else "api.push.apple.com"
            client = httpx.AsyncClient(http2=True, base_url=f"https://{host}", timeout=10,
                                      verify=self._tls if certificate_auth else True)
            self._clients[environment] = client
        headers = {
            "apns-push-type": "voip" if voip else "alert",
            "apns-topic": self.config.bundle_id + (".voip" if voip else ""),
            "apns-priority": "10",
            # Never wake the app later for a call that is no longer ringing.
            "apns-expiration": "0" if voip else str(int(time.time()) + 3600),
        }
        if not certificate_auth:
            headers["authorization"] = self._authorization()
        response = await client.post(f"/3/device/{token}", headers=headers, json=payload)
        if response.status_code != 200:
            try:
                reason = str(response.json().get("reason", "Unknown"))
            except (ValueError, AttributeError):
                reason = "InvalidResponse"
            raise APNsError(response.status_code, reason)

    async def close(self) -> None:
        for client in self._clients.values():
            await client.aclose()
        self._clients.clear()

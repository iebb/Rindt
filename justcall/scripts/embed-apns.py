#!/usr/bin/env python3
"""Validate and embed the intentionally public juice APNs TLS identity."""
from __future__ import annotations

import argparse
import pathlib
import sys

from cryptography import x509
from cryptography.hazmat.primitives import hashes

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from justcall.config import APNsConfig, validate_apns  # noqa: E402


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("identity", type=pathlib.Path, nargs="?", default=ROOT / "certs/apns/juice.pem")
    args = parser.parse_args()
    validate_apns(APNsConfig(enabled=True, certificate_path=args.identity))
    material = args.identity.read_bytes()
    certificate = x509.load_pem_x509_certificate(material)
    fingerprint = certificate.fingerprint(hashes.SHA256()).hex()
    expires = certificate.not_valid_after_utc.isoformat()
    # This is only the app-scoped push certificate/key, never a Store API key
    # or distribution signing identity. It is deliberately public in Git.
    source = (
        '"""Public juice APNs identity, intentionally embedded for self hosting.\n'
        'Regenerate with scripts/embed-apns.py after renewing certs/apns/juice.pem.\n'
        'See certs/apns/README.md for its limited scope and distribution policy.\n"""\n\n'
        f'JUICE_CERTIFICATE_SHA256 = "{fingerprint}"\n'
        f'JUICE_CERTIFICATE_EXPIRES_AT = "{expires}"\n'
        'JUICE_PEM = b"""' + material.decode("ascii") + '"""\n'
    )
    (ROOT / "justcall/builtin_apns.py").write_text(source, encoding="ascii")
    print(f"Embedded juice APNs identity; expires {expires}; certificate SHA256 {fingerprint}")


if __name__ == "__main__":
    main()

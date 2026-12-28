#!/usr/bin/env python3
"""Regenerates test/fixtures/webdav/*.pem (spec webdav-remote, design 10.1).

Needs the `cryptography` package. The files are public test material: a test
certificate authority and leaf certificates for localhost. Nothing that signs
anything real is created, and the keys are never used outside the tests.

  ca.pem                 test authority, trusted by the tests
  server.pem/.key        valid leaf for localhost, 127.0.0.1 and ::1 (20 years)
  other_server.pem/.key  leaf signed by another authority: untrusted
  expired_server.pem/.key leaf signed by ca.pem that expired in 2021
  wrong_host_server.pem/.key leaf signed by ca.pem for another.example only
"""
import datetime
import ipaddress
import pathlib

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

OUT = pathlib.Path(__file__).resolve().parent.parent / "test" / "fixtures" / "webdav"
NOW = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)
TWENTY_YEARS = datetime.timedelta(days=365 * 20)


def name(cn):
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])


def make_ca(cn):
    key = ec.generate_private_key(ec.SECP256R1())
    cert = (
        x509.CertificateBuilder()
        .subject_name(name(cn)).issuer_name(name(cn))
        .public_key(key.public_key()).serial_number(x509.random_serial_number())
        .not_valid_before(NOW - datetime.timedelta(days=1)).not_valid_after(NOW + TWENTY_YEARS)
        .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
        .add_extension(x509.KeyUsage(True, False, False, False, False, True, True, False, False), critical=True)
        .sign(key, hashes.SHA256())
    )
    return key, cert


def make_leaf(ca_key, ca_cert, cn, sans, start, end):
    key = ec.generate_private_key(ec.SECP256R1())
    cert = (
        x509.CertificateBuilder()
        .subject_name(name(cn)).issuer_name(ca_cert.subject)
        .public_key(key.public_key()).serial_number(x509.random_serial_number())
        .not_valid_before(start).not_valid_after(end)
        .add_extension(x509.SubjectAlternativeName(sans), critical=False)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
        .add_extension(x509.ExtendedKeyUsage([x509.oid.ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
        .sign(ca_key, hashes.SHA256())
    )
    return key, cert


def write(stem, key, cert):
    (OUT / f"{stem}.pem").write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    if key is not None:
        (OUT / f"{stem}.key").write_bytes(key.private_bytes(
            serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    local = [x509.DNSName("localhost"), x509.IPAddress(ipaddress.ip_address("127.0.0.1")),
             x509.IPAddress(ipaddress.ip_address("::1"))]
    ca_key, ca = make_ca("Save Sync test CA")
    write("ca", None, ca)
    write("server", *make_leaf(ca_key, ca, "localhost", local, NOW - datetime.timedelta(days=1), NOW + TWENTY_YEARS)[::1])
    other_key, other = make_ca("Another test CA")
    write("other_server", *make_leaf(other_key, other, "localhost", local, NOW - datetime.timedelta(days=1), NOW + TWENTY_YEARS))
    old = datetime.datetime(2020, 1, 1, tzinfo=datetime.timezone.utc)
    write("expired_server", *make_leaf(ca_key, ca, "localhost", local, old, datetime.datetime(2021, 1, 1, tzinfo=datetime.timezone.utc)))
    write("wrong_host_server", *make_leaf(ca_key, ca, "another.example", [x509.DNSName("another.example")], NOW - datetime.timedelta(days=1), NOW + TWENTY_YEARS))


if __name__ == "__main__":
    main()

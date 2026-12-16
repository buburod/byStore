#!/usr/bin/env python3
"""Generate synthetic BST-IDN-0002 fixtures using independent OpenSSL and Python HMAC.

Requires OpenSSL 3 with PKCS12KDF and AES-CBC. Fixed salts/IVs and the public test
password are exclusively for deterministic synthetic test vectors. Never use
these parameters to protect real identities. The PKCS#12 KDF is OpenSSL's.
"""
import argparse
import base64
import hashlib
import hmac
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent
PASSWORD = b"fixture"
DATA = "1.2.840.113549.1.7.1"
ENCRYPTED = "1.2.840.113549.1.7.6"
PBES2 = "1.2.840.113549.1.5.13"
PBKDF2 = "1.2.840.113549.1.5.12"
HMAC_SHA1 = "1.2.840.113549.2.7"
HMAC_SHA256 = "1.2.840.113549.2.9"
SHA1 = "1.3.14.3.2.26"
SHA256 = "2.16.840.1.101.3.4.2.1"
BAG = "1.2.840.113549.1.12.10.1."
AES = {128: "2.16.840.1.101.3.4.1.2", 192: "2.16.840.1.101.3.4.1.22",
       256: "2.16.840.1.101.3.4.1.42", 0: "2.16.840.1.101.3.4.1.99"}
SALT = bytes(range(1, 17))
IV = bytes(range(17, 33))
MAC_SALT = bytes(range(33, 49))


def der(tag, data):
    n = len(data)
    if n < 128:
        length = bytes([n])
    else:
        raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
        length = bytes([0x80 | len(raw)]) + raw
    return bytes([tag]) + length + data


def seq(*parts):
    return der(0x30, b"".join(parts))


def octets(data):
    return der(0x04, data)


def explicit(data):
    return der(0xa0, data)


def integer(n):
    raw = n.to_bytes(max(1, (n.bit_length() + 7) // 8), "big")
    return der(0x02, (b"\x00" if raw[0] & 0x80 else b"") + raw)


def oid(value):
    arcs = [int(x) for x in value.split(".")]
    result = bytes([40 * arcs[0] + arcs[1]])
    for n in arcs[2:]:
        digits = [n & 127]
        n >>= 7
        while n:
            digits.append(0x80 | (n & 127))
            n >>= 7
        result += bytes(reversed(digits))
    return der(0x06, result)


def algorithm(identifier, parameters=b"\x05\x00"):
    return seq(oid(identifier), parameters)


def openssl(*args, data=b""):
    return subprocess.run([ARGS.openssl, *args], input=data, capture_output=True, check=True).stdout


def encrypt(data, bits=256, rounds=600000, prf="sha256"):
    actual_bits = bits if bits else 256
    key = hashlib.pbkdf2_hmac(prf, PASSWORD, SALT, max(1, rounds), actual_bits // 8)
    ciphertext = openssl("enc", f"-aes-{actual_bits}-cbc", "-K", key.hex(), "-iv", IV.hex(),
                         "-nosalt", data=data)
    params = seq(octets(SALT), integer(rounds), algorithm(HMAC_SHA256 if prf == "sha256" else HMAC_SHA1))
    alg = algorithm(PBES2, seq(algorithm(PBKDF2, params), algorithm(AES[bits], octets(IV))))
    return alg, ciphertext


def encrypted_safe(data, **options):
    alg, ciphertext = encrypt(data, **options)
    return seq(oid(ENCRYPTED), explicit(seq(integer(0), seq(oid(DATA), alg, der(0x80, ciphertext)))))


def data_safe(data):
    return seq(oid(DATA), explicit(octets(data)))


def bag(kind, value):
    return seq(oid(BAG + str(kind)), explicit(value))


def key_bag(**options):
    alg, ciphertext = encrypt((ROOT / "synthetic-key.pk8").read_bytes(), **options)
    return bag(2, seq(alg, octets(ciphertext)))


def cert_bag():
    return bag(3, seq(oid("1.2.840.113549.1.9.22.1"), explicit(octets((ROOT / "synthetic-cert.der").read_bytes()))))


def pfx(safes, mac_rounds=600000, mac_hash="sha256", mac_present=True):
    authenticated = seq(*safes)
    content = [integer(3), data_safe(authenticated)]
    if mac_present:
        digest_size = hashlib.new(mac_hash).digest_size
        key = openssl("kdf", "-binary", "-keylen", str(digest_size), "-kdfopt", f"digest:{mac_hash}",
                      "-kdfopt", "hexpass:" + (PASSWORD.decode().encode("utf-16-be") + b"\0\0").hex(),
                      "-kdfopt", "hexsalt:" + MAC_SALT.hex(), "-kdfopt", "id:3",
                      "-kdfopt", f"iter:{max(1, mac_rounds)}", "PKCS12KDF")
        mac = hmac.new(key, authenticated, mac_hash).digest()
        content.append(seq(seq(algorithm(SHA256 if mac_hash == "sha256" else SHA1), octets(mac)),
                           octets(MAC_SALT), integer(mac_rounds)))
    return seq(*content)


def main():
    profiles = {}
    plain = data_safe(seq(bag(1, (ROOT / "synthetic-key.pk8").read_bytes()), cert_bag()))
    for rounds in (0, 1, 599999, 600000, 1200000, 1200001):
        profiles[f"mac-{rounds}.p12"] = pfx([plain], mac_rounds=rounds)
    profiles["missing-mac.p12"] = pfx([plain], mac_present=False)
    for rounds in (0, 1, 599999, 600000, 1200000, 1200001):
        profiles[f"pbkdf2-{rounds}.p12"] = pfx([data_safe(seq(key_bag(rounds=rounds), cert_bag()))])
    for bits in (128, 192, 256, 0):
        name = f"aes-{bits}" if bits else "unknown-cipher"
        profiles[f"{name}.p12"] = pfx([data_safe(seq(key_bag(bits=bits), cert_bag()))])
    # Two independent encrypted safes and a nested shrouded key exercise risk union.
    nested = seq(bag(6, seq(key_bag(bits=128, rounds=599999, prf="sha1"))))
    profiles["mixed-nested.p12"] = pfx([
        encrypted_safe(nested, rounds=600000),
        encrypted_safe(seq(cert_bag()), rounds=1),
    ], mac_rounds=1, mac_hash="sha1")
    profiles["duplicate-keys.p12"] = pfx([data_safe(seq(key_bag(rounds=1), key_bag(rounds=1), cert_bag()))])
    alg, ciphertext = encrypt((ROOT / "synthetic-key.pk8").read_bytes(), rounds=1)
    broken_key = bag(2, seq(alg, octets(ciphertext[:-16] + bytes(16))))
    profiles["duplicate-keys-bad-first.p12"] = pfx([data_safe(seq(broken_key, key_bag(rounds=1), cert_bag()))])
    profiles["aggregate-over.p12"] = pfx([
        encrypted_safe(seq(cert_bag()), rounds=1200000, prf="sha1"),
        encrypted_safe(seq(cert_bag()), rounds=1200000, prf="sha1"),
    ], mac_rounds=1200000)
    # Keep the three independently prepared legacy vectors alongside the generated
    # vectors. Text fixtures remain visible to Git and recovery tooling.
    vector_path = ROOT / "synthetic-pkcs12-vectors.json"
    previous = json.loads(vector_path.read_text())
    legacy_names = ("legacy-3des.p12", "legacy-rc2-40.p12", "unprotected-nomac-keybag.p12")
    vectors = {name: previous[name] for name in legacy_names}
    vectors.update({name: base64.b64encode(value).decode("ascii") for name, value in profiles.items()})
    vector_path.write_text(json.dumps(vectors, indent=2, sort_keys=True) + "\n")
    lines = [f"{hashlib.sha256(value).hexdigest()}  {name}" for name, value in sorted(profiles.items())]
    (ROOT / "profile-sha256.txt").write_text("\n".join(lines) + "\n")
    print(f"Generated {len(profiles)} deterministic synthetic profiles")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--openssl", default="openssl")
    ARGS = parser.parse_args()
    main()

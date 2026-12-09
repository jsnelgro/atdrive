# Prints the known answers in Tests/ATDriveCoreTests/CryptoVectorTests.swift, computed without
# any ATDrive code: python3 Tests/vectors/crypto_vectors.py (needs the `cryptography` package).
# `--json` writes them to crypto_vectors.json instead, which the web client's tests read
# (web/tests/vectors.test.ts): rerun it after changing anything here.
import base64, hashlib, hmac, json, os, struct, sys
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF, HKDFExpand
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

def b(r): return bytes(r)
def b64(x): return base64.b64encode(x).decode().rstrip('=')
out = {}
_print = print
def print(name, value):
    out[name] = value
    if "--json" not in sys.argv: _print(name, value)
def hkdf(ikm, info, n=32): return HKDF(hashes.SHA256(), n, None, info).derive(ikm)
space = "at://did:plc:test/space/app.atdrive.drive/default"
key = b(range(0,32)); second = b(range(100,132)); recovery = b(range(32,64))
out.update(space=space, key=b64(key), secondKey=b64(second), recoveryKey=b64(recovery))

# key IDs, subkeys and fingerprints
print("keyID", hkdf(key, b"atdrive key id v1", 8).hex())
print("secondKeyID", hkdf(second, b"atdrive key id v1", 8).hex())
print("chunkerSeed", hkdf(key, b"atdrive chunker seed v1").hex())
print("fingerprint", hkdf(key, b"atdrive key fingerprint v1").hex())

# chunks: the ID names the chunk and is all it takes to decrypt it
chunk_id = hmac.new(hkdf(key, b"atdrive chunk id v1"), b"hello world", hashlib.sha256).digest()
print("chunkID", b64(chunk_id))
print("chunk", AESGCM(hkdf(chunk_id, b"atdrive chunk key v1")).encrypt(b"\0"*12, b"hello world", None).hex())

# sealing
aad = b"".join(p.encode()+b"\0" for p in ["atdrive record v2", space, "app.atdrive.node", "3jzfcijpj2z2a"])
nonce = b(range(0xa0,0xac))
ct = AESGCM(hkdf(key, b"atdrive record sealing v1")).encrypt(nonce, b'{"name":"notes.txt","size":42}', aad)
print("sealing", b64(nonce+ct))
out.update(sealingRecord={"collection": "app.atdrive.node", "rkey": "3jzfcijpj2z2a", "payload": '{"name":"notes.txt","size":42}'})

# recovery wrap
info = b"atdrive keyring v2\0" + space.encode() + b"\0"
nonce = b(range(0xb0,0xbc))
ct = AESGCM(hkdf(recovery, b"atdrive recovery wrap v1")).encrypt(nonce, key+second, info)
print("recovery", b64(nonce+ct))

# a public link's keyring: the link key wraps the raw keys, with the keyring info as associated data
link_key = b(range(192,224))
nonce = b(range(0xc0,0xcc))
ct = AESGCM(hkdf(link_key, b"atdrive link key v1")).encrypt(nonce, key+second, info)
out.update(linkKey=b64(link_key))
print("link", b64(nonce+ct))

# HPKE (RFC 9180), DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-256-GCM
KEM_ID, KDF_ID, AEAD_ID = 0x0020, 0x0001, 0x0002
def extract(salt, ikm): return hmac.new(salt if salt else b"\0"*32, ikm, hashlib.sha256).digest()
def expand(prk, info, n): return HKDFExpand(hashes.SHA256(), n, info).derive(prk)
def labeled_extract(suite, salt, label, ikm): return extract(salt, b"HPKE-v1"+suite+label+ikm)
def labeled_expand(suite, prk, label, info, n): return expand(prk, struct.pack(">H", n)+b"HPKE-v1"+suite+label+info, n)
kem_suite = b"KEM"+struct.pack(">H", KEM_ID)
hpke_suite = b"HPKE"+struct.pack(">HHH", KEM_ID, KDF_ID, AEAD_ID)
def pub(sk): return sk.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
def extract_and_expand(dh, kem_context):
    return labeled_expand(kem_suite, labeled_extract(kem_suite, b"", b"eae_prk", dh), b"shared_secret", kem_context, 32)
def key_schedule(mode, shared, info):
    ctx = bytes([mode]) + labeled_extract(hpke_suite, b"", b"psk_id_hash", b"") + labeled_extract(hpke_suite, b"", b"info_hash", info)
    secret = labeled_extract(hpke_suite, shared, b"secret", b"")
    return labeled_expand(hpke_suite, secret, b"key", ctx, 32), labeled_expand(hpke_suite, secret, b"base_nonce", ctx, 12)
def seal_base(skE, pkR, info, pt):
    enc = pub(skE); dh = skE.exchange(pkR)
    k, n = key_schedule(0, extract_and_expand(dh, enc+pkR.public_bytes(Encoding.Raw, PublicFormat.Raw)), info)
    return enc, AESGCM(k).encrypt(n, pt, b"")
def seal_auth(skE, pkR, skS, info, pt):
    enc = pub(skE); pkRm = pkR.public_bytes(Encoding.Raw, PublicFormat.Raw)
    dh = skE.exchange(pkR) + skS.exchange(pkR)
    k, n = key_schedule(2, extract_and_expand(dh, enc+pkRm+pub(skS)), info)
    return enc, AESGCM(k).encrypt(n, pt, b"")


device = X25519PrivateKey.from_private_bytes(b(range(64,96)))
sender = X25519PrivateKey.from_private_bytes(b(range(128,160)))
eph = X25519PrivateKey.from_private_bytes(b(range(160,192)))
enc, ct = seal_auth(eph, device.public_key(), sender, info, key+second)
print("sender", b64(pub(sender))); print("enc", b64(enc)); print("ct", b64(ct))

dh = device.exchange(X25519PublicKey.from_public_bytes(enc)) + device.exchange(sender.public_key())
k, n = key_schedule(2, extract_and_expand(dh, enc+pub(device)+pub(sender)), info)
assert AESGCM(k).decrypt(n, ct, b"") == key+second

# pairing codes (v3) and the sharing key verification code (v2): SHA-256 of the label, each
# string, then each key; every 8 bytes, as a number modulo 10^10, give 10 digits, in groups of 5
def code(label, strings, keys, digits):
    digest = hashlib.sha256(b"".join(x+b"\0" for x in [label]+strings) + b"".join(keys)).digest()
    text = "".join("%010d" % (int.from_bytes(digest[i*8:i*8+8], "big") % 10**10) for i in range(digits//10))
    return " ".join(text[i:i+5] for i in range(0, len(text), 5))
newdev, approver = pub(device), pub(sender)
print("request", code(b"atdrive pairing request v3", [space.encode()], [newdev], 20))
print("approval", code(b"atdrive pairing approval v3", [space.encode()], [approver, newdev], 20))
pairs = sorted([("did:plc:alice", newdev), ("did:plc:bob", approver)])
print("verification", code(b"atdrive sharing key verification v2", [d.encode() for d, _ in pairs], [k for _, k in pairs], 40))

out.update(devicePrivateKey=b64(b(range(64,96))))

# the recovery key as it's written: Crockford base32 of the key and a 3-byte checksum, in
# groups of 4
def crockford(data):
    alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    bits = "".join(f"{x:08b}" for x in data)
    return "".join(alphabet[int(bits[i:i+5], 2)] for i in range(0, len(bits), 5))
text = crockford(recovery + hashlib.sha256(b"atdrive recovery key checksum v1" + recovery).digest()[:3])
print("recoveryKeyText", "-".join(text[i:i+4] for i in range(0, len(text), 4)))
if "--json" in sys.argv:
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "crypto_vectors.json")
    with open(path, "w") as f:
        json.dump(out, f, indent=2, sort_keys=True)
        f.write("\n")

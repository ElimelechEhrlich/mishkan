#!/usr/bin/env python3
"""Checks a downloaded Mishkan Muse package before it is installed.

Usage:
    python3 verify_package.py <staging-folder> <pinned-signing-key.pem>

The staging folder holds manifest.json, manifest.sig and every file the
manifest lists, as downloaded. The pinned key is the one kept at
installation, never the downloaded one. Prints {"ok": true, "version": ...}
and exits 0 only when:
  - manifest.sig is a valid Ed25519 signature over the exact bytes of
    manifest.json, made by the pinned key;
  - the downloaded signing-key.pem (if listed) is the pinned key;
  - every listed file exists, stays inside the folder, and has the listed
    SHA-256.
Otherwise prints {"ok": false, "reason": ...} and exits 1: install nothing.
"""

import base64
import hashlib
import json
import os
import subprocess
import sys
import tempfile


def fail(reason):
    print(json.dumps({"ok": False, "reason": reason}))
    return 1


def verify_signature(key_pem, message, signature):
    """True when signature is the key's Ed25519 signature over message."""
    try:
        from cryptography.exceptions import InvalidSignature
        from cryptography.hazmat.primitives.asymmetric.ed25519 import (
            Ed25519PublicKey)
        from cryptography.hazmat.primitives.serialization import (
            load_pem_public_key)
    except ImportError:
        return verify_with_openssl(key_pem, message, signature)
    key = load_pem_public_key(key_pem)
    if not isinstance(key, Ed25519PublicKey):
        return False
    try:
        key.verify(signature, message)
        return True
    except InvalidSignature:
        return False


def verify_with_openssl(key_pem, message, signature):
    with tempfile.TemporaryDirectory() as folder:
        paths = {}
        for name, data in (("key.pem", key_pem), ("msg", message),
                           ("sig", signature)):
            paths[name] = os.path.join(folder, name)
            with open(paths[name], "wb") as handle:
                handle.write(data)
        result = subprocess.run(
            ["openssl", "pkeyutl", "-verify", "-pubin", "-inkey",
             paths["key.pem"], "-rawin", "-in", paths["msg"],
             "-sigfile", paths["sig"]],
            capture_output=True, check=False)
        return result.returncode == 0


def main():
    if len(sys.argv) != 3:
        return fail("usage: verify_package.py <staging> <pinned-key.pem>")
    root = os.path.realpath(sys.argv[1])
    with open(sys.argv[2], "rb") as handle:
        pinned = handle.read()
    try:
        with open(os.path.join(root, "manifest.json"), "rb") as handle:
            manifest_bytes = handle.read()
        with open(os.path.join(root, "manifest.sig"), "rb") as handle:
            signature = base64.b64decode(handle.read().strip(), validate=True)
    except (OSError, ValueError):
        return fail("manifest.json or manifest.sig missing or unreadable")
    if not verify_signature(pinned, manifest_bytes, signature):
        return fail("signature is not valid for the pinned key")
    manifest = json.loads(manifest_bytes.decode("utf-8"))
    files = manifest.get("files")
    if not isinstance(files, list) or not files:
        return fail("manifest lists no files")
    for entry in files:
        path = entry.get("path") if isinstance(entry, dict) else None
        expected = entry.get("sha256") if isinstance(entry, dict) else None
        if not isinstance(path, str) or not isinstance(expected, str):
            return fail("manifest entry without path or sha256")
        full = os.path.realpath(os.path.join(root, path))
        if not full.startswith(root + os.sep):
            return fail("path leaves the package: " + path)
        try:
            with open(full, "rb") as handle:
                data = handle.read()
        except OSError:
            return fail("missing file: " + path)
        if hashlib.sha256(data).hexdigest() != expected:
            return fail("sha256 mismatch: " + path)
        if path == "signing-key.pem" and data.strip() != pinned.strip():
            return fail("signing key differs from the pinned key")
    print(json.dumps({"ok": True, "version": manifest.get("version")}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

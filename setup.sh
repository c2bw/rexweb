#!/usr/bin/env bash
set -euo pipefail

uid=${REXWEB_UID:-10001}
gid=${REXWEB_GID:-10001}
[[ $uid =~ ^[1-9][0-9]*$ && $gid =~ ^[1-9][0-9]*$ ]] || {
  echo "Set REXWEB_UID and REXWEB_GID to non-root numeric IDs." >&2
  exit 1
}
umask 077
stage=$(mktemp -d .rexweb-secrets.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT

python3 - "$stage" "${1:-}" 3<&0 <<'PY'
import base64
import getpass
import hashlib
from pathlib import Path
import secrets
import sys
import os

directory = Path(sys.argv[1])
mode = sys.argv[2]
if mode == "--password-stdin":
    with os.fdopen(3, "r") as source:
        password = source.readline().rstrip("\n")
elif mode == "" and os.isatty(3):
    password = getpass.getpass("Operator password: ")
    if password != getpass.getpass("Confirm operator password: "):
        sys.exit("Passwords do not match.")
else:
    sys.exit("Run setup.sh in a terminal, or provide a password on stdin with --password-stdin.")
if len(password) < 12:
    sys.exit("Use an operator password of at least 12 characters.")

salt = secrets.token_bytes(16)
iterations = 210_000
digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations)
b64 = lambda data: base64.b64encode(data).decode("ascii")
(directory / "secret_key_base").write_text(secrets.token_hex(64) + "\n")
(directory / "operator_password_hash").write_text(
    f"pbkdf2_sha256${iterations}${b64(salt)}${b64(digest)}\n"
)
PY

chmod 0400 "$stage/secret_key_base" "$stage/operator_password_hash"
if [[ $(id -u) == 0 ]]; then
  chown "$uid:$gid" "$stage/secret_key_base" "$stage/operator_password_hash"
elif [[ $uid != "$(id -u)" || $gid != "$(id -g)" ]]; then
  docker run --rm --pull=never --network=none --read-only --user 0:0 \
    --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE \
    --security-opt no-new-privileges:true \
    --mount "type=bind,src=$(pwd)/$stage,dst=/secrets" \
    --entrypoint /usr/bin/chown "${REXWEB_IMAGE:-ghcr.io/c2bw/rexweb:0.1.0}" \
    "$uid:$gid" /secrets/secret_key_base /secrets/operator_password_hash
fi
# An existing directory is never overwritten, even during concurrent setup.
mv -T --no-clobber "$stage" secrets
if [[ -d $stage ]]; then
  echo "secrets already exists. Move it aside before generating new credentials." >&2
  exit 1
fi
echo "Created secrets/ for container UID:GID $uid:$gid."

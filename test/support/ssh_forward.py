"""Run sshd in a disposable Debian container with OpenSSH and /run/sshd."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

image = os.environ["REXWEB_TEST_SSHD_IMAGE"]
with tempfile.TemporaryDirectory(prefix="rw-ssh-", dir="/tmp") as directory:
    root = Path(directory)
    server = root / "server"
    server.mkdir(mode=0o700)
    for key in (server / "host", root / "client"):
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
    (root / "client.pub").rename(server / "authorized_keys")
    (server / "config").write_text("""Port 2222
HostKey /fixture/host
AuthorizedKeysFile /run/authorized_keys
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
AllowUsers root
MaxSessions 0
AllowTcpForwarding local
AllowStreamLocalForwarding local
AllowAgentForwarding no
""")
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(server / "remote"))
        listener.listen()
        listener.settimeout(4)
        container = subprocess.check_output([
            "docker", "run", "--rm", "--pull=never", "-d",
            "-p", "127.0.0.1::2222", "-v", f"{server}:/fixture:ro",
            "--entrypoint", "/bin/sh", image, "-ec",
            "cp /fixture/authorized_keys /run/authorized_keys && exec /usr/sbin/sshd -D -e -f /fixture/config"
        ], text=True).strip()
        try:
            address = subprocess.check_output(["docker", "port", container, "2222/tcp"], text=True)
            port = address.strip().split(":")[-1]
            (root / "known").write_text(f"[127.0.0.1]:{port} " + (server / "host.pub").read_text())
            args = [arg.replace("/fixture/", directory + "/", 1).replace("PORT", port)
                    for arg in json.loads(sys.argv[1])]
            client = subprocess.Popen(["ssh", *args], env={**os.environ, "SSH_AUTH_SOCK": ""})
            try:
                for _ in range(400):
                    if (root / "local").exists() or client.poll() is not None:
                        break
                    time.sleep(0.01)
                with socket.socket(socket.AF_UNIX) as local:
                    local.settimeout(4)
                    local.connect(str(root / "local"))
                    local.sendall(b"x")
                    with listener.accept()[0] as remote:
                        remote.settimeout(4)
                        assert remote.recv(1) == b"x"
                        remote.sendall(b"y")
                        assert local.recv(1) == b"y"
            finally:
                client.terminate()
                client.wait(timeout=5)
        finally:
            subprocess.run(["docker", "stop", "-t", "2", container], check=True)

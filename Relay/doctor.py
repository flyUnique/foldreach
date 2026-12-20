#!/usr/bin/env python3
"""Optional self-host smoke test. Only use the verified offline bundle and a disposable, networkless namespace."""
import argparse
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tarfile
import tempfile

sys.dont_write_bytecode = True
import images

ROOT = Path(__file__).resolve().parents[1]


def probe():
    """Invoked inside the test container, never directly on the host."""
    import asyncio
    import http.client
    import time
    import admin, center, server  # Check the same modules loaded by the coordinator.
    for attempt in range(50):
        if asyncio.run(server.probe_turn("127.0.0.1")):
            break
        time.sleep(.2)
    else:
        raise ValueError()
    process = subprocess.Popen(["/gateway", "-origin", "https://control.example.org", "-mesh", "desk.example.org"],
                               stdout=subprocess.DEVNULL)
    try:
        for attempt in range(50):
            request = http.client.HTTPConnection("127.0.0.1", 8787, timeout=3)
            try:
                request.request("GET", "/?client=wechat", headers={"Host": "control.example.org"})
                response = request.getresponse()
                if response.status != 200 or b"Foldreach" not in response.read():
                    raise ValueError()
                print("OK")
                return
            except ConnectionRefusedError:
                time.sleep(.2)
            finally:
                request.close()
        raise ValueError()
    finally:
        process.terminate()
        process.wait(timeout=5)


def exercise(docker, arch, labels):
    """Both containers share a private loopback. The only credential is a temporary random test secret."""
    gateway = ROOT / "dist/gateway" / ("foldreach-gateway-linux-" + arch)
    if (arch not in images.ARCHES or not gateway.is_file() or gateway.resolve() != gateway
            or not os.access(gateway, os.X_OK)):
        raise ValueError()
    common = ["run", "--rm", "--pull=never", "--platform", "linux/" + arch, "--read-only",
              "--cap-drop=ALL", "--security-opt=no-new-privileges:true"]
    with tempfile.TemporaryDirectory() as temp:
        secret = Path(temp) / "turn-secret"
        secret.write_bytes(secrets.token_hex(32).encode())
        secret.chmod(0o600)
        turn = docker(*common, "-d", "--network=none", "--cap-add=NET_BIND_SERVICE",
                      "--user", f"{os.geteuid()}:{os.getegid()}", "--tmpfs", "/tmp:mode=1777,noexec,nosuid,nodev",
                      "-v", f"{secret}:/run/turn-secret:ro",
                      "-v", f"{ROOT}/Relay/turnserver.conf:/defaults.conf:ro",
                      "-v", f"{ROOT}/Relay/deploy/turn.sh:/turn.sh:ro",
                      "-e", "TURN_HOST=turn.example.org", "-e", "BIND=127.0.0.1", "-e", "PUBLIC_IP=127.0.0.1",
                      "--entrypoint", "/bin/sh", labels["turn"], "/turn.sh")
        if not re.fullmatch("[0-9a-f]{64}", turn):
            raise ValueError()
        try:
            if docker("inspect", "--format", "{{.HostConfig.NetworkMode}}", turn) != "none":
                raise ValueError()
            result = docker(*common, "--network=container:" + turn, "--user=65534:65534",
                            "-v", f"{ROOT}/Relay:/app:ro", "-v", f"{gateway}:/gateway:ro",
                            "-w", "/app", labels["python"], "python", "-B", "-c", "import doctor; doctor.probe()")
            if result != "OK":
                raise ValueError()
        finally:
            docker("container", "rm", "-f", turn)


def main():
    argparse.ArgumentParser(description="使用已导入镜像，在临时隔离容器中检查协调组件、TURN 和网页网关。").parse_args()
    sys.path.insert(0, str(ROOT / "release"))
    import verify
    verify.verify(ROOT)
    print("已核对自部署包。正在检查本机 Docker 和离线镜像。", flush=True)
    docker = images.local_docker
    labels = images.installed(docker)
    arch = docker("version", "--format", "{{.Server.Arch}}")
    docker("compose", "version")
    print("正在隔离容器中检查协调组件、TURN 和网页网关。", flush=True)
    exercise(docker, arch, labels)
    print(f"Linux {arch} 自检通过。已收到 STUN 响应并打开微信入口。未绑定主机端口，未访问实际站点。")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, AttributeError, IndexError, TypeError, tarfile.TarError,
            subprocess.SubprocessError):
        sys.exit("自检未通过。请检查干净的自部署目录、镜像导入、网关执行权限与本机 Docker Compose。")

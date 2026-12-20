#!/usr/bin/env python3
"""Operate one local Foldreach deployment. Configuration is JSON, never executable shell."""

import argparse
import asyncio
from contextlib import closing
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import time

from center import _claim, _private
import images
from server import TurnPool, object_fields, probe_turn


DEPLOY = Path(__file__).resolve().with_name("deploy")
KEYS = {"center": ("host-token", "turn-secret", "admin-token", "metrics-token"), "turn": ("turn-secret",)}
LIMITS = {
    "ADMIN_PORT": (1024, 65535), "MAX_CONNECTIONS": (1, 8192), "REQUESTS_PER_MINUTE": (1, 60000),
    "AUDIT_DAYS": (1, 365), "AUDIT_LIMIT": (1, 100000), "MAX_GRANTS": (1, 10000),
    "REPLICAS": (1, 2), "TURN_PROBE_INTERVAL": (1, 3600), "RELAY_ONLY": (0, 1), "MAX_WAITING": (1, 8192)
}


def require(condition):
    if not condition:
        raise ValueError()


def config(path):
    values = json.loads(path.read_text(), object_pairs_hook=object_fields)
    role = values["ROLE"]
    require(role in KEYS)
    expected = json.loads((DEPLOY / (role + ".example.json")).read_text())
    require(values.keys() == expected.keys())
    require(re.fullmatch("host|container:[0-9a-f]{64}", values["NETWORK"]))
    ipaddress.IPv4Address(str(values["BIND"]))
    if role == "center":
        for key, (minimum, maximum) in LIMITS.items():
            require(type(values[key]) is int and minimum <= values[key] <= maximum)
        require(values["DEFAULT_CAP"] in ("blocked", "view", "control"))
        require(values["MAX_WAITING"] < values["MAX_CONNECTIONS"])
        require(not values["ADMIN_ORIGIN"]
                or re.fullmatch(r"https://[a-z0-9][a-z0-9.-]*(?::[0-9]{1,5})?", values["ADMIN_ORIGIN"]))
        TurnPool([values["SIGNAL_DOMAIN"]])
        TurnPool(values["TURN_HOSTS"].split(","))
    else:
        TurnPool([values["TURN_HOST"]])
        ipaddress.IPv4Address(str(values["PUBLIC_IP"]))
    return values


def secret(path):
    _private(path)
    value = path.read_bytes()
    require(re.fullmatch(b"[0-9a-f]{64}\n?", value))
    return value.rstrip(b"\n")


def save_config(home, values):
    with tempfile.NamedTemporaryFile(dir=home, delete=False) as out:
        out.write((json.dumps(values, ensure_ascii=False, indent=4) + "\n").encode())
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, home / "config.json")


def initialize(home, source, turn_secret):
    settings = config(source)
    role = settings["ROLE"]
    require((role == "turn") == bool(turn_secret))
    shared = secret(turn_secret) if turn_secret else None
    home.mkdir(mode=0o700)
    (home / "keys").mkdir(mode=0o700)
    if role == "center":
        (home / "state").mkdir(mode=0o700)
        (home / "tls").mkdir(mode=0o700)
    for key in KEYS[role]:
        value = shared or secrets.token_hex(32).encode()
        with (home / "keys" / key).open("xb") as out:
            out.write(value + b"\n")
    save_config(home, settings)


def verify(path):
    _private(path)
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=3)) as db:
        db.execute("PRAGMA trusted_schema=OFF")
        require(db.execute("PRAGMA user_version").fetchone()[0] == 1)
        require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)])
        require(not db.execute("PRAGMA foreign_key_check").fetchone())
        tables = {row[0] for row in db.execute("SELECT name FROM sqlite_schema WHERE type='table'")}
        require(tables == {"devices", "grants", "events"})
        require(not db.execute("SELECT 1 FROM sqlite_schema WHERE type IN ('trigger','view')").fetchone())
        for table in ("devices", "grants"):
            require(not db.execute(f"SELECT 1 FROM {table} WHERE cap NOT IN ('control','view','blocked')").fetchone())
        return db.execute("SELECT count(*) FROM grants").fetchone()[0]


def copy_database(source, destination, quarantine=False):
    """Use the online backup API and publish without replacing an existing file."""
    _private(destination.parent, directory=True)
    require(not destination.exists())
    verify(source)
    deadline = time.monotonic() + 30

    def check_deadline(status, remaining, total):
        if time.monotonic() >= deadline:
            raise TimeoutError()

    with tempfile.NamedTemporaryFile(dir=destination.parent) as temp:
        with closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True)) as src, \
                closing(sqlite3.connect(temp.name)) as dst:
            src.backup(dst, pages=256, progress=check_deadline)
            if quarantine:
                with dst:
                    dst.execute("UPDATE grants SET cap='blocked', revision=revision+1")
                    dst.execute("INSERT INTO events(at,kind) VALUES(?, 'restored')", (int(time.time()),))
        verify(Path(temp.name))
        os.fsync(temp.fileno())
        os.link(temp.name, destination)


def transfer(home, path, restore):
    _private(home, directory=True)
    settings = config(home / "config.json")
    require(settings["ROLE"] == "center")
    state = home / "state"
    _private(state, directory=True)
    db = state / "center.sqlite3"
    if not restore:
        copy_database(db, path)
        return
    lock = _claim(state)
    try:
        require(not db.exists() and not os.fstat(lock).st_size)
        verify(path)
        settings["DEFAULT_CAP"] = "blocked"
        save_config(home, settings)
        copy_database(path, db, quarantine=True)
    finally:
        os.close(lock)


class Deployment:
    """One deterministic Compose project per private installation directory."""

    def __init__(self, home):
        _private(home, directory=True)
        require(not any(char in str(home) for char in "\n\r:$"))
        self.home = home
        self.values = config(home / "config.json")
        self.role = self.values["ROLE"]
        self.env = {key: str(value) for key, value in self.values.items()}
        self.env.update(PATH=os.environ["PATH"], HOME=str(Path.home()), SERVICE_HOME=str(home),
                        SERVICE_UID=str(os.geteuid()), SERVICE_GID=str(os.getegid()))
        name = "foldreach-" + hashlib.sha256(str(home).encode()).hexdigest()[:16]
        self.compose = ["compose", "--env-file", "/dev/null", "--project-name", name,
                        "-f", str(DEPLOY / ("compose." + self.role + ".yaml"))]
        require(self.docker("context", "inspect", "--format", "{{.Endpoints.docker.Host}}").startswith("unix://"))

    def docker(self, *command, timeout=30):
        result = subprocess.run(["docker", *command], check=True, capture_output=True, env=self.env,
                                timeout=timeout, text=True)
        return result.stdout.strip()

    def validate_tls(self, tls):
        """Catch wrong DNS names, validity periods and key usage before replacing healthy replicas."""
        try:
            self.docker("run", "--rm", "--pull=never", "--network=none", "--read-only", "--cap-drop=ALL",
                        "--security-opt=no-new-privileges:true",
                        "--user", f"{self.env['SERVICE_UID']}:{self.env['SERVICE_GID']}",
                        "-v", str(DEPLOY / "probe.py") + ":/probe.py:ro",
                        "-v", str(tls / "fullchain.pem") + ":/cert.pem:ro",
                        "-v", str(tls / "privkey.pem") + ":/key.pem:ro",
                        "-e", "CERT_FILE=/cert.pem", "-e", "KEY_FILE=/key.pem", "-e", "SIGNAL_DOMAIN",
                        self.env.get("FOLDREACH_PYTHON_IMAGE", images.IMAGES["python"]),
                        "python", "-IB", "/probe.py", "certificate")
        except subprocess.CalledProcessError as error:
            if error.returncode != 1:
                raise
            raise ssl.SSLError() from error

    def validate(self, *, before_deploy):
        if os.environ.get("FOLDREACH_OFFLINE") == "1":
            aliases = images.installed(self.docker)
            self.env.update(FOLDREACH_PYTHON_IMAGE=aliases["python"], FOLDREACH_TURN_IMAGE=aliases["turn"])
        keys = self.home / "keys"
        _private(keys, directory=True)
        values = [secret(keys / name) for name in KEYS[self.role]]
        require(len(set(values)) == len(values))
        if self.role == "center":
            require(all((DEPLOY.parent / source).is_file() for source in (
                "server.py", "center.py", "admin.py", "deploy/probe.py", "panel/index.html",
                "panel/app.css", "panel/app.js", "panel/mark.svg")))
            _private(self.home / "state", directory=True)
            tls = self.home / "tls"
            _private(tls, directory=True)
            _private(tls / "privkey.pem")
            require((tls / "fullchain.pem").is_file() and not (tls / "fullchain.pem").is_symlink())
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(tls / "fullchain.pem", tls / "privkey.pem", password="")
            if before_deploy:
                self.validate_tls(tls)
        else:
            require((DEPLOY.parent / "turnserver.conf").is_file() and (DEPLOY / "turn.sh").is_file())
        self.docker(*self.compose, "config", "--quiet")

    def instances(self):
        output = self.docker(*self.compose, "ps", "-q")
        ids = output.splitlines()
        require(len(ids) == self.values.get("REPLICAS", 1) and
                all(re.fullmatch("[a-f0-9]{64}", item) for item in ids))
        return ids

    def probe(self, container):
        if self.role == "turn":
            if self.values["NETWORK"] == "host":
                if not asyncio.run(probe_turn(self.values["BIND"])):
                    raise ValueError()
                return {}
            self.docker("run", "--rm", "--pull=never", "--read-only", "--cap-drop=ALL",
                        "--network=container:" + container,
                        "-v", str(DEPLOY / "probe.py") + ":/probe.py:ro",
                        "-v", str(DEPLOY.parent / "server.py") + ":/server.py:ro",
                        self.env.get("FOLDREACH_PYTHON_IMAGE", images.IMAGES["python"]),
                        "python", "-B", "/probe.py", "turn", self.values["BIND"])
            return {}
        return json.loads(self.docker("exec", container, "python", "-B", "/app/probe.py", "status"))

    def wait(self, container=None):
        for attempt in range(16):
            try:
                return self.probe(container or self.instances()[0])
            except (ValueError, subprocess.CalledProcessError):
                if attempt == 15:
                    raise
                time.sleep(.5)

    def switch(self):
        ids = self.instances()
        require(self.role == "center" and len(ids) == 2)
        owner = self.probe(ids[0])["instance"]
        identifiers = [self.docker("exec", item, "python", "-B", "/app/probe.py", "instance") for item in ids]
        require(len(set(identifiers)) == 2 and owner in identifiers)
        active = identifiers.index(owner)
        self.docker("stop", "--time", "10", ids[active])
        try:
            require(self.wait(ids[1 - active])["instance"] == identifiers[1 - active])
        finally:
            self.docker("start", ids[active])
        print("备用实例已接管，原实例已重新启动。")

    def execute(self, action):
        if action == "stop":
            self.docker(*self.compose, "down", "--timeout", "10")
            return
        self.validate(before_deploy=action in ("validate", "deploy"))
        if action == "validate":
            return
        if action == "deploy":
            args = ["--scale", "coordinator=" + self.env["REPLICAS"]] if self.role == "center" else []
            self.docker(*self.compose, "up", "-d", "--pull", "never", "--force-recreate", *args, timeout=90)
        if action == "switch":
            self.switch()
        state = self.wait()
        if self.role == "center":
            print(f"TLS 和管理服务正常，受管设备对 {int(state['managed'])}，等待登记 {int(state['waiting'])}，"
                  f"TURN 探测通过 {int(state['reachable'])}/{int(state['nodes'])}。")
        else:
            print("TURN 节点已响应本机 TCP 3478 的 STUN 探测。")


def cli():
    parser = argparse.ArgumentParser(description="管理一套本机 Foldreach 协调服务或 TURN 节点")
    commands = parser.add_subparsers(dest="action", required=True)
    actions = {
        "init": "按模板新建独立服务目录与密钥",
        "validate": "检查配置、权限、Compose 和本地证书文件",
        "deploy": "创建或重建本服务，并检查接入点",
        "check": "探测协调服务、策略存储和节点，或本机 TURN",
        "switch": "在两份协调实例间切换，现有信令会断开",
        "stop": "只停止当前目录对应的服务，保留配置和数据",
        "backup": "在线备份管理数据库，不含密钥",
        "restore": "恢复至空实例，所有设备对先禁止接入",
        "verify": "只读检查数据库备份"
    }
    for name, help_text in actions.items():
        command = commands.add_parser(name, help=help_text, description=help_text)
        if name != "verify":
            command.add_argument("home", type=Path)
        if name == "init":
            command.add_argument("config", type=Path)
            command.add_argument("--turn-secret-file", type=Path)
        if name in ("backup", "restore", "verify"):
            command.add_argument("file", type=Path)
    args = parser.parse_args()
    if args.action == "verify":
        print(f"校验通过，共 {verify(args.file.absolute())} 条设备对记录。")
        return
    require(not args.home.is_symlink())
    home = args.home.resolve()
    require(not home.is_relative_to(DEPLOY.parents[1]) and not home.is_symlink())
    if args.action == "init":
        initialize(home, args.config, args.turn_secret_file)
    elif args.action in ("backup", "restore"):
        transfer(home, args.file.absolute(), args.action == "restore")
        if args.action == "restore":
            print("已暂停备份中的全部设备对，新登记也需单独复核后解除限制。")
    else:
        Deployment(home).execute(args.action)
    print("操作完成。")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        cli()
    except FileExistsError:
        sys.exit("目标已存在。请使用新的独立目录或备份文件名。")
    except FileNotFoundError:
        sys.exit("缺少文件或命令。请检查部署目录、配置、密钥、证书以及 Docker 安装。")
    except (ssl.SSLError, PermissionError):
        sys.exit("TLS 或文件检查未通过。请核对证书域名、有效期、服务器用途、私钥匹配和文件权限。")
    except (BlockingIOError, sqlite3.Error):
        sys.exit("数据库不可用。请检查备份完整性，恢复时请选择没有运行实例的空目录。")
    except subprocess.SubprocessError:
        sys.exit("容器操作或探测未通过。请检查 Docker、本地镜像、端口、证书域名和服务状态。")
    except (OSError, KeyError, ValueError, TypeError, AttributeError):
        sys.exit("操作未完成。请对照配置模板核对路径、权限、实例数量和备份状态。")

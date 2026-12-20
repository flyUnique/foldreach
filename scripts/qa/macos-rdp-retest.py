#!/usr/bin/env python3
"""Check macOS RDP clients and optionally exercise a real Windows connection.

The script only accepts a private IPv4 address and never accepts, forwards, or
records a password. Microsoft clients receive an RDP URI. FreeRDP receives only
``/v:host:port`` and owns its normal credential prompt.
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import platform
import shutil
import socket
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable
from urllib.parse import unquote, urlsplit


RDP_X224_REQUEST = bytes.fromhex("030000130ee000000000000100080003000000")
CLIENT_ORDER = ("bundled-freerdp", "microsoft-remote-desktop", "windows-app", "freerdp")


@dataclass(frozen=True)
class Client:
    kind: str
    path: Path


def is_private_ipv4(host: str) -> bool:
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return False
    if not isinstance(address, ipaddress.IPv4Address):
        return False
    return any(address in ipaddress.ip_network(network) for network in (
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"
    ))


def rdp_uri(host: str, port: int) -> str:
    return f"rdp://full%20address=s%3A{host}%3A{port}"


def valid_rdp_uri(uri: str, host: str, port: int) -> bool:
    try:
        parsed = urlsplit(uri)
    except ValueError:
        return False
    return (
        parsed.scheme == "rdp"
        and not parsed.path
        and not parsed.query
        and not parsed.fragment
        and unquote(parsed.netloc) == f"full address=s:{host}:{port}"
    )


def _quiet_run(command: list[str]) -> subprocess.CompletedProcess[str] | None:
    try:
        return subprocess.run(command, check=False, capture_output=True, text=True)
    except (OSError, ValueError):
        return None


def _app_from_mdfind(bundle_ids: Iterable[str]) -> Path | None:
    mdfind = shutil.which("mdfind")
    if not mdfind:
        return None
    for bundle_id in bundle_ids:
        result = _quiet_run([mdfind, f'kMDItemCFBundleIdentifier == "{bundle_id}"c'])
        if result and result.returncode == 0:
            for line in result.stdout.splitlines():
                candidate = Path(line.strip())
                if candidate.suffix == ".app" and candidate.is_dir():
                    return candidate
    return None


def _first_app(bundle_ids: Iterable[str], fallback_names: Iterable[str]) -> Path | None:
    found = _app_from_mdfind(bundle_ids)
    if found:
        return found
    for name in fallback_names:
        for root in (Path("/Applications"), Path.home() / "Applications"):
            candidate = root / name
            if candidate.is_dir():
                return candidate
    return None


def _executable_candidates(names: Iterable[str]) -> Path | None:
    fixed_roots = (Path("/opt/homebrew/bin"), Path("/usr/local/bin"), Path("/opt/local/bin"))
    for name in names:
        located = shutil.which(name)
        if located:
            return Path(located)
        for root in fixed_roots:
            candidate = root / name
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return candidate
    return None


def _bundled_freerdp() -> Path | None:
    configured = os.environ.get("FOLDREACH_APP_BUNDLE")
    roots = [Path(configured)] if configured else []
    roots.extend((Path("/Applications/Foldreach.app"), Path.home() / "Applications/Foldreach.app"))
    for root in roots:
        executable = root / "Contents/Helpers/mfreerdp.app/Contents/MacOS/MacFreeRDP"
        if executable.is_file() and os.access(executable, os.X_OK):
            return executable
    return None


def detect_clients() -> dict[str, Client | None]:
    return {
        "bundled-freerdp": (
            Client("bundled-freerdp", binary)
            if (binary := _bundled_freerdp()) else None
        ),
        "microsoft-remote-desktop": (
            Client("microsoft-remote-desktop", app)
            if (app := _first_app(
                ("com.microsoft.rdc.macos", "com.microsoft.rdc.macos.beta", "com.microsoft.rdc.mac"),
                ("Microsoft Remote Desktop.app",),
            )) else None
        ),
        "windows-app": (
            Client("windows-app", app)
            if (app := _first_app(("com.microsoft.windowsapp",), ("Windows App.app",))) else None
        ),
        "freerdp": (
            Client("freerdp", binary)
            if (binary := _executable_candidates(("xfreerdp", "xfreerdp3"))) else None
        ),
    }


def choose_client(clients: dict[str, Client | None], requested: str) -> Client | None:
    choices = CLIENT_ORDER if requested == "auto" else (requested,)
    return next((clients[kind] for kind in choices if clients.get(kind)), None)


def probe_rdp(host: str, port: int, timeout: float) -> dict[str, Any]:
    result: dict[str, Any] = {
        "tcp_reachable": False,
        "x224_valid": False,
        "response_bytes": 0,
        "error": None,
    }
    try:
        with socket.create_connection((host, port), timeout=timeout) as connection:
            result["tcp_reachable"] = True
            connection.settimeout(timeout)
            connection.sendall(RDP_X224_REQUEST)
            response = connection.recv(4096)
            result["response_bytes"] = len(response)
            result["x224_valid"] = len(response) >= 2 and response[:2] == b"\x03\x00"
            if not result["x224_valid"]:
                result["error"] = "invalid_x224_response"
    except TimeoutError:
        result["error"] = "timeout"
    except ConnectionRefusedError:
        result["error"] = "connection_refused"
    except OSError:
        result["error"] = "network_error"
    return result


def launch_client(client: Client, host: str, port: int, uri: str) -> subprocess.Popen[bytes]:
    if client.kind in ("microsoft-remote-desktop", "windows-app"):
        command = ["open", "-a", str(client.path), uri]
    else:
        command = [str(client.path), f"/v:{host}:{port}"]
    # Do not capture client output. The system client owns authentication and
    # its normal prompt must remain visible to the tester.
    return subprocess.Popen(command, stdin=None, stdout=None, stderr=None)


def _process_ids_for_path(path: Path) -> list[int]:
    result = _quiet_run(["ps", "-axo", "pid=,command="])
    if not result or result.returncode != 0:
        return []
    needle = str(path).lower()
    stem = path.stem.lower()
    pids: list[int] = []
    for line in result.stdout.splitlines():
        fields = line.strip().split(maxsplit=1)
        if len(fields) != 2 or (needle not in fields[1].lower() and stem not in fields[1].lower()):
            continue
        try:
            pids.append(int(fields[0]))
        except ValueError:
            continue
    return pids


def _has_established_socket(host: str, port: int, pids: Iterable[int]) -> bool | None:
    lsof = shutil.which("lsof")
    if not lsof:
        return None
    for pid in pids:
        result = _quiet_run([
            lsof, "-nP", "-a", "-p", str(pid), "-iTCP", "-sTCP:ESTABLISHED"
        ])
        if result and result.returncode == 0 and f"{host}:{port}" in result.stdout:
            return True
    return False


def _write_report(path: Path, report: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    data = json.dumps(report, ensure_ascii=False, indent=2) + "\n"
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            output.write(data)
    except BaseException:
        try:
            os.close(descriptor)
        except OSError:
            pass
        raise


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True, help="Private IPv4 address of the Windows RDP host")
    parser.add_argument("--port", type=int, default=3389)
    parser.add_argument("--client", choices=(*CLIENT_ORDER, "auto"), default="auto")
    parser.add_argument("--connect", action="store_true", help="Launch the selected client after the probe")
    parser.add_argument("--interactive", action="store_true",
                        help="Ask for confirmation after the client shows the Windows desktop")
    parser.add_argument("--keep-open", action="store_true",
                        help="Leave a FreeRDP process started by this test running")
    parser.add_argument("--wait-seconds", type=float, default=8.0,
                        help="Seconds to wait for a client transport socket")
    parser.add_argument("--timeout", type=float, default=3.0, help="RDP probe socket timeout")
    parser.add_argument("--report", type=Path, help="Write a mode-600 JSON report")
    args = parser.parse_args(argv)
    if not is_private_ipv4(args.host):
        parser.error("--host must be a private IPv4 address")
    if not 1 <= args.port <= 65535:
        parser.error("--port must be between 1 and 65535")
    if args.timeout <= 0 or args.wait_seconds < 0:
        parser.error("--timeout must be positive and --wait-seconds cannot be negative")
    if args.interactive:
        args.connect = True
    return args


def run(args: argparse.Namespace, *, clients: dict[str, Client | None] | None = None,
        probe=probe_rdp, launcher=launch_client, sleeper=time.sleep,
        input_fn=input) -> tuple[int, dict[str, Any]]:
    clients = clients if clients is not None else detect_clients()
    uri = rdp_uri(args.host, args.port)
    selected = choose_client(clients, args.client)
    report: dict[str, Any] = {
        "platform": platform.system(),
        "host": args.host,
        "port": args.port,
        "uri": uri,
        "uri_valid": valid_rdp_uri(uri, args.host, args.port),
        "clients": {kind: client is not None for kind, client in clients.items()},
        "selected_client": selected.kind if selected else None,
        "tcp_reachable": False,
        "x224_valid": False,
        "response_bytes": 0,
        "transport_established": None,
        "desktop_confirmed": None,
        "launched": False,
        "error": None,
        "status": "failed",
    }
    if platform.system() != "Darwin":
        report["error"] = "macOS_required"
    elif not report["uri_valid"]:
        report["error"] = "invalid_rdp_uri"
    else:
        report.update(probe(args.host, args.port, args.timeout))
        if not report["x224_valid"]:
            report["error"] = report["error"] or "rdp_service_unreachable"
        elif selected is None:
            report["error"] = "no_requested_client"
        elif not args.connect:
            report["status"] = "passed"
        else:
            try:
                process = launcher(selected, args.host, args.port, uri)
                report["launched"] = True
            except (OSError, ValueError):
                report["error"] = "client_launch_failed"
            else:
                sleeper(args.wait_seconds)
                pids = [process.pid] if selected.kind in ("bundled-freerdp", "freerdp") else _process_ids_for_path(selected.path)
                report["transport_established"] = _has_established_socket(args.host, args.port, pids)
                if args.interactive:
                    if report["transport_established"] is True:
                        try:
                            answer = input_fn("看到 Windows 桌面后输入 yes，其他输入视为失败。 ").strip().lower()
                        except (EOFError, KeyboardInterrupt):
                            answer = ""
                        report["desktop_confirmed"] = answer in ("yes", "y")
                    else:
                        report["desktop_confirmed"] = False
                if report["transport_established"] is True and (not args.interactive or report["desktop_confirmed"]):
                    report["status"] = "passed"
                elif report["transport_established"] is None:
                    report["error"] = "lsof_unavailable"
                else:
                    report["error"] = "client_did_not_establish_session"
                if selected.kind in ("bundled-freerdp", "freerdp") and not args.keep_open and process.poll() is None:
                    process.terminate()
    return (0 if report["status"] == "passed" else 1), report


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    code, report = run(args)
    if args.report:
        _write_report(args.report, report)
    print(json.dumps(report, ensure_ascii=False, sort_keys=True))
    return code


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Verify the local build in empty directories. Optional Docker exercise stays inside isolated namespaces."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / "dist"
BASE = "Foldreach-" + json.loads((ROOT / "release/version.json").read_bytes())["version"]


def require(value, message):
    if not value:
        raise ValueError(message)


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def unpack(archive, destination):
    """The builder writes regular files only. Extract once, without trusting archive permissions or paths."""
    top = archive.stem
    target = destination / top
    target.mkdir()
    names = set()
    with zipfile.ZipFile(archive) as package:
        require(sum(entry.file_size for entry in package.infolist()) < 512 * 1024 ** 2, "Unexpected package size")
        for entry in package.infolist():
            path = PurePosixPath(entry.filename)
            mode = entry.external_attr >> 16
            require(path.parts and path.parts[0] == top and len(path.parts) > 1 and ".." not in path.parts
                    and path.as_posix() == entry.filename and not any(c in entry.filename for c in "\\:\r\n\0")
                    and entry.filename.casefold() not in names and stat.S_ISREG(mode)
                    and stat.S_IMODE(mode) in (0o644, 0o755), "Unexpected ZIP entry")
            names.add(entry.filename.casefold())
            output = destination / path
            output.parent.mkdir(parents=True, exist_ok=True)
            with package.open(entry) as reader, output.open("xb") as writer:
                shutil.copyfileobj(reader, writer, 1024 * 1024)
            output.chmod(stat.S_IMODE(mode))
    return target


def run(folder, *args, reject=False):
    clean = {key: value for key, value in os.environ.items() if key in ("HOME", "PATH", "TMPDIR", "LANG")}
    result = subprocess.run([sys.executable, "-B", "-W", "error", *args], cwd=folder, env=clean,
                            capture_output=True, text=True, timeout=240)
    require(result.returncode == (1 if reject else 0) and "Traceback" not in result.stderr,
            f"Unexpected result for {args[0]}: {result.stderr[:200]}")
    if not reject and "--json" not in args:
        print(result.stdout.strip(), flush=True)
    return result.stdout


def negative_tests(package):
    extra = package / "unexpected"
    extra.write_text("extra")
    run(package, "release/verify.py", reject=True)
    extra.unlink()
    link = package / "Relay" / "unexpected"
    link.symlink_to("server.py")
    run(package, "Relay/bundle.py", "--check", reject=True)
    run(package, "release/verify.py", reject=True)
    link.unlink()
    selected = package / "Relay" / "deploy" / "center.example.json"
    original = selected.read_bytes()
    selected.write_bytes(original + b"\n")
    run(package, "Relay/bundle.py", "--check", reject=True)
    run(package, "release/verify.py", reject=True)
    selected.write_bytes(original)
    layer = max((package / "runtime").iterdir(), key=lambda path: path.stat().st_size)
    with layer.open("r+b") as stream:
        original = stream.read(1)
        stream.seek(0)
        stream.write(bytes([original[0] ^ 1]))
    run(package, "Relay/images.py", "check", reject=True)
    with layer.open("r+b") as stream:
        stream.write(original)
    print("PASS unexpected file, symlink, modified template and damaged image layer all rejected", flush=True)


def runtime_matrix(package):
    """Start each real runtime on loopback only. A cross-platform Docker engine may emulate the guest CPU."""
    sys.path.insert(0, str(package / "Relay"))
    sys.dont_write_bytecode = True
    import images, doctor

    run_docker = images.local_docker
    require(run_docker("context", "inspect", "--format", "{{.Endpoints.docker.Host}}").startswith("unix://"),
            "A local Docker socket is required")
    for arch in images.ARCHES:
        created = []
        for _, tag, _, _, _ in images.runtime(arch, images.reader(package / "runtime")):
            if not run_docker("image", "ls", "--filter", "reference=" + tag, "-q"):
                created.append(tag)
        # Simulate the CPU selection of a deployment host. Every image and container operation is real.
        def select(*args):
            if args == ("version", "--format", "{{.Server.Arch}}"):
                return arch
            return run_docker(*args)

        try:
            labels = images.installed(select, load=True)
            doctor.exercise(run_docker, arch, labels)
            print("PASS", arch, "offline Python, real coturn STUN and native gateway", flush=True)
        finally:
            for tag in created:
                if run_docker("image", "ls", "--filter", "reference=" + tag, "-q"):
                    run_docker("image", "rm", tag)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exercise", action="store_true", help="Load host runtime and run the isolated Docker suite")
    parser.add_argument("--runtime-matrix", action="store_true", help="Smoke-test both Linux architectures in local Docker")
    args = parser.parse_args()
    checks = {name: sha for sha, name in (line.split("  ", 1) for line in (DIST / "SHA256SUMS").read_text().splitlines())}
    source = f"{BASE}-source.zip"
    server = f"self-host/{BASE}-selfhost.zip"
    for name in (server, source):
        artifact = DIST / name
        require(digest(artifact) == checks[name], "Rebuild and verify the delivery before running this test")
        record = artifact.with_suffix(".zip.sha256")
        require(record.is_file() and not record.is_symlink()
                and record.read_bytes() == f"{checks[name]}  {artifact.name}\n".encode(),
                "Expected a matching standalone ZIP checksum")
    with tempfile.TemporaryDirectory(prefix="foldreach-clean-") as work:
        directory = Path(work).resolve()
        package = unpack(DIST / server, directory)
        require(digest(package / source) == checks[source], "Nested source differs from standalone source")
        project = unpack(package / source, directory)
        for child in (project, package):
            run(child, "release/verify.py")
        run(project, "release/version.py")
        run(package, "Relay/bundle.py", "--check")
        run(package, "Relay/images.py", "check")
        check = json.loads(run(package, "release/preflight.py", "--target", "center", "--target", "turn",
                               "--target", "gateway", "--json"))
        require(check["summary"] == {"missing": 4, "invalid": 0, "configured": 0}, "Unexpected site settings")
        for name in ("amd64", "arm64"):
            require(os.access(package / f"dist/gateway/foldreach-gateway-linux-{name}", os.X_OK),
                    "Gateway is missing executable permission")
        negative_tests(package)
        run(package, "release/verify.py")
        if args.runtime_matrix:
            runtime_matrix(package)
            run(package, "release/verify.py")
        if args.exercise:
            run(package, "Relay/images.py", "load")
            run(package, "Relay/doctor.py")
            env = {key: value for key, value in os.environ.items() if key in ("HOME", "PATH", "TMPDIR", "LANG")}
            env.update(FOLDREACH_TEST_PACKAGE=str(package), FOLDREACH_OFFLINE="1")
            for test in ("scripts/test-compose-gateway.sh", "Relay/test-ops.sh"):
                subprocess.run(["bash", test], cwd=project, env=env, check=True)
            run(package, "release/verify.py")
        print("PASS unpacked source, clean deployment, offline image integrity and preflight")


if __name__ == "__main__":
    main()

"""Optional managed grants. One local process owns the SQLite catalog and live links."""

import asyncio
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import fcntl
import hashlib
import os
from pathlib import Path
import re
import secrets
import sqlite3
import stat
import time
import unicodedata


_CAPS = ("blocked", "view", "control")
_DIGEST = re.compile("[0-9a-f]{64}")
_METADATA = """
    label TEXT NOT NULL DEFAULT '',
    team TEXT NOT NULL DEFAULT '',
    cap TEXT NOT NULL DEFAULT 'control' CHECK (cap IN ('blocked', 'view', 'control')),
    revision INTEGER NOT NULL DEFAULT 1
"""
_SCHEMA = f"""
    BEGIN IMMEDIATE;
    CREATE TABLE devices (
        id TEXT PRIMARY KEY,
        platform TEXT,
        {_METADATA}
    );
    CREATE TABLE grants (
        id TEXT PRIMARY KEY,
        hostID TEXT NOT NULL REFERENCES devices(id),
        viewerID TEXT NOT NULL REFERENCES devices(id),
        registered INTEGER NOT NULL,
        {_METADATA},
        UNIQUE(hostID, viewerID)
    );
    CREATE TABLE events (
        id INTEGER PRIMARY KEY,
        at INTEGER NOT NULL,
        kind TEXT NOT NULL,
        scope TEXT,
        target TEXT,
        previous TEXT,
        cap TEXT
    );
    CREATE INDEX events_at ON events(at);
    PRAGMA user_version=1;
    COMMIT;
"""


class Conflict(Exception):
    """A concurrent admin changed the same record."""


@dataclass(frozen=True)
class Grant:
    id: str
    host: str
    viewer: str
    platform: str


def _effective(*caps):
    return min(caps, key=_CAPS.index)


def _private(path, directory=False):
    info = path.lstat()
    kind = stat.S_ISDIR if directory else stat.S_ISREG
    if (not kind(info.st_mode) or info.st_uid != os.geteuid()
            or stat.S_IMODE(info.st_mode) != (0o700 if directory else 0o600)
            or not directory and info.st_nlink != 1):
        raise ValueError("Expected a private state directory (0700) and files (0600)")


def _claim(path):
    path.mkdir(mode=0o700, exist_ok=True)
    _private(path, directory=True)
    lock = path / "leader.lock"
    handle = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        _private(lock)
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return handle
    except BaseException:
        os.close(handle)
        raise


class _Catalog:
    """All SQLite access stays on one worker; signaling never blocks on disk I/O."""

    def __init__(self, directory, audit_limit, audit_days, max_grants, default_cap):
        self.limit = audit_limit
        self.days = audit_days
        self.max_grants = max_grants
        self.default_cap = default_cap
        path = directory / "center.sqlite3"
        try:
            os.close(os.open(path, os.O_CREAT | os.O_EXCL | os.O_RDWR | os.O_NOFOLLOW, 0o600))
            fresh = True
        except FileExistsError:
            fresh = False
        _private(path)
        if not fresh and not path.stat().st_size:
            raise ValueError("Empty catalog; refusing to replace it")
        self._files = {file: file.lstat() for file in (directory, path, directory / "leader.lock")}
        self.db = sqlite3.connect(path, timeout=1)
        try:
            self.db.row_factory = sqlite3.Row
            self.db.execute("PRAGMA trusted_schema=OFF")
            self.db.execute("PRAGMA foreign_keys=ON")
            self.db.execute("PRAGMA temp_store=MEMORY")
            if fresh:
                self.db.executescript(_SCHEMA)
            if (self.db.execute("PRAGMA user_version").fetchone()[0] != 1
                    or self.db.execute("PRAGMA quick_check").fetchone()[0] != "ok"
                    or self.db.execute("PRAGMA foreign_key_check").fetchone()):
                raise ValueError("Unsupported or damaged catalog")
            self.snapshot()
            with self.db:
                self._event("started")
        except BaseException:
            self.db.close()
            raise

    def perform(self, operation, *args):
        # SQLite can continue reading an unlinked database through a live file
        # descriptor. Never answer a policy request against that stale inode.
        for path, expected in self._files.items():
            actual = path.lstat()
            if (not os.path.samestat(actual, expected) or actual.st_mode != expected.st_mode
                    or actual.st_uid != expected.st_uid or stat.S_ISREG(actual.st_mode)
                    and (actual.st_nlink != 1 or not actual.st_size)):
                raise OSError("Catalog location changed")
        return operation(*args)

    def _event(self, kind, scope=None, target=None, previous=None, cap=None):
        now = int(time.time())
        self.db.execute("INSERT INTO events(at, kind, scope, target, previous, cap) VALUES(?,?,?,?,?,?)",
                        (now, kind, scope, target, previous, cap))
        self.db.execute("DELETE FROM events WHERE id <= (SELECT MAX(id) FROM events) - ?", (self.limit,))
        self.db.execute("DELETE FROM events WHERE at < ?", (now - self.days * 86400,))

    def check(self, grant, stage):
        with self.db:
            row = self.db.execute(
                """SELECT g.hostID, g.viewerID, h.platform, g.cap, h.cap, v.cap
                   FROM grants g JOIN devices h ON g.hostID=h.id JOIN devices v ON g.viewerID=v.id
                   WHERE g.id=?""", (grant.id,)).fetchone()
            if row is None:
                if stage != "online" or self.db.execute("SELECT count(*) FROM grants").fetchone()[0] >= self.max_grants:
                    return None
                if self.db.execute("SELECT 1 FROM grants WHERE hostID=? AND viewerID=?",
                                   (grant.host, grant.viewer)).fetchone():
                    return None
                if self.db.execute("SELECT 1 FROM devices WHERE id=? AND platform!=?",
                                   (grant.host, grant.platform)).fetchone():
                    return None
                self.db.executemany("INSERT OR IGNORE INTO devices(id) VALUES(?)", [(grant.host,), (grant.viewer,)])
                self.db.execute("UPDATE devices SET platform=? WHERE id=?", (grant.platform, grant.host))
                self.db.execute("INSERT INTO grants(id,hostID,viewerID,registered,cap) VALUES(?,?,?,?,?)",
                                (grant.id, grant.host, grant.viewer, int(time.time()), self.default_cap))
                self._event("enrolled", "grants", grant.id)
                caps = [item[0] for item in self.db.execute("SELECT cap FROM devices WHERE id IN (?,?)",
                                                            (grant.host, grant.viewer))]
                cap = _effective(self.default_cap, *caps)
            else:
                if row[:3] != (grant.host, grant.viewer, grant.platform):
                    return None
                cap = _effective(*row[3:])
            if cap == "blocked":
                return None
            if stage == "online":
                self.db.execute("UPDATE grants SET registered=? WHERE id=?", (int(time.time()), grant.id))
            if stage in ("online", "paired"):
                self._event(stage, "grants", grant.id, cap=cap)
            return cap

    def edit(self, scope, identifier, changes):
        if scope not in ("devices", "grants") or not _DIGEST.fullmatch(identifier):
            raise ValueError()
        if (not isinstance(changes, dict) or type(changes.get("revision")) is not int or len(changes) < 2
                or changes.keys() - {"label", "group", "cap", "revision"}):
            raise ValueError()
        for key, size in (("label", 64), ("group", 32)):
            label = changes.get(key, "")
            if (not isinstance(label, str) or len(label) > size
                    or any(unicodedata.category(char)[0] == "C" for char in label)):
                raise ValueError()
        with self.db:
            row = self.db.execute(f"SELECT * FROM {scope} WHERE id=?", (identifier,)).fetchone()
            if not row:
                raise KeyError()
            if row["revision"] != changes["revision"]:
                raise Conflict()
            cap = changes.get("cap", row["cap"])
            if cap not in _CAPS:
                raise ValueError()
            label = changes.get("label", row["label"]).strip()
            team = changes.get("group", row["team"]).strip()
            self.db.execute(f"UPDATE {scope} SET label=?, team=?, cap=?, revision=revision+1 WHERE id=?",
                            (label, team, cap, identifier))
            kind = "restriction" if cap != row["cap"] else "renamed"
            self._event(kind, scope, identifier, row["cap"], cap)
            return cap

    def snapshot(self):
        devices = [dict(row) for row in self.db.execute(
            "SELECT id, platform, label, team AS 'group', cap, revision FROM devices ORDER BY rowid DESC")]
        grants = [dict(row) for row in self.db.execute(
            """SELECT id, hostID, viewerID, registered, label, team AS 'group', cap, revision
               FROM grants ORDER BY registered DESC, rowid DESC""")]
        caps = {item["id"]: item["cap"] for item in devices}
        for grant in grants:
            grant["effective"] = _effective(grant["cap"], caps[grant["hostID"]], caps[grant["viewerID"]])
        events = [dict(row) for row in self.db.execute(
            "SELECT * FROM events WHERE at>=? ORDER BY id DESC LIMIT 100", (int(time.time()) - self.days * 86400,))]
        return dict(devices=devices, grants=grants, events=events)

    def maintain(self):
        with self.db:
            self.db.execute("DELETE FROM events WHERE at < ?", (int(time.time()) - self.days * 86400,))

    def ready(self):
        return self.db.execute("SELECT count(*) FROM grants").fetchone()[0] >= 0


class Center:
    """Bind live streams to authenticated grants, never to a viewer-supplied identity."""

    @classmethod
    async def open(cls, directory, *, audit_limit=5000, audit_days=30, max_grants=2000, default_cap="control"):
        if not (1 <= audit_limit <= 100000 and 1 <= audit_days <= 365 and 1 <= max_grants <= 10000):
            raise ValueError("Invalid catalog bounds")
        if default_cap not in _CAPS:
            raise ValueError("Invalid initial cap")
        directory = Path(directory)
        lock = _claim(directory)
        worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="catalog")
        try:
            if os.fstat(lock).st_size and not (directory / "center.sqlite3").exists():
                raise ValueError("Missing existing catalog; refusing to recreate")
            catalog = await asyncio.get_running_loop().run_in_executor(
                worker, _Catalog, directory, audit_limit, audit_days, max_grants, default_cap)
            if not os.fstat(lock).st_size:
                os.write(lock, b"initialized\n")
                os.fsync(lock)
            return cls(lock, worker, catalog)
        except BaseException:
            worker.shutdown()
            os.close(lock)
            raise

    def __init__(self, lock, worker, catalog):
        self._lock = lock
        self._worker = worker
        self._catalog = catalog
        self._links = {}
        self._recent = {}
        self._updated = asyncio.Event()
        self.version = secrets.token_hex(12)
        self.denied = 0
        self.checks = 0
        self.failed = False

    async def _run(self, operation, *args):
        if self.failed:
            raise OSError("Catalog unavailable")
        try:
            return await asyncio.get_running_loop().run_in_executor(
                self._worker, self._catalog.perform, operation, *args)
        except (OSError, sqlite3.Error) as exc:
            self.failed = True
            for writer in self._links:
                writer.close()
            self.notify()
            raise OSError("Catalog unavailable") from exc

    async def close(self):
        if self._lock is not None:
            try:
                await asyncio.get_running_loop().run_in_executor(self._worker, self._catalog.db.close)
            finally:
                self._worker.shutdown()
                os.close(self._lock)
                self._lock = None

    def notify(self):
        self.version = secrets.token_hex(12)
        self._updated.set()
        self._updated = asyncio.Event()

    async def wait(self, version, seconds=12):
        if version == self.version:
            try:
                await asyncio.wait_for(self._updated.wait(), seconds)
            except asyncio.TimeoutError:
                pass

    @staticmethod
    def identify(request):
        host, viewer, platform = (request.get(key) for key in ("hostID", "viewerID", "platform"))
        if (not all(isinstance(item, str) and _DIGEST.fullmatch(item) for item in (host, viewer))
                or host == viewer or platform not in ("macos", "windows", "linux")):
            return None
        identifier = hashlib.sha256(("foldreach/managed/v1/" + request["room"]).encode()).hexdigest()
        return Grant(identifier, host, viewer, platform)

    async def check(self, grant, stage, writer=None):
        try:
            access = await self._run(self._catalog.check, grant, stage)
        except OSError:
            return None
        if access is None:
            self.denied += 1
            if stage == "online":
                self.notify()
            return None
        if stage == "policy":
            self.checks += 1
            previous = self._recent.get(grant.id)
            self._recent[grant.id] = time.monotonic()
            if previous is not None and time.monotonic() - previous < 20:
                return access
        else:
            self._links[writer] = (grant, stage, access)
            self._recent.pop(grant.id, None)
        self.notify()
        return access

    def depart(self, writer):
        self._links.pop(writer, None)
        self.notify()

    async def edit(self, scope, identifier, changes):
        cap = await self._run(self._catalog.edit, scope, identifier, changes)
        for writer, (grant, stage, access) in self._links.items():
            affected = (identifier == grant.id if scope == "grants"
                        else identifier in (grant.host, grant.viewer))
            if affected and (cap == "blocked" or stage == "paired" and access == "control" and cap == "view"):
                writer.close()
        self.notify()

    async def snapshot(self):
        result = await self._run(self._catalog.snapshot)
        states = {grant.id: ("waiting" if stage == "online" else "signaling")
                  for grant, stage, _ in self._links.values()}
        now = time.monotonic()
        for grant in result["grants"]:
            recent = now - self._recent.get(grant["id"], -60) < 20 and grant["effective"] != "blocked"
            grant["state"] = states.get(grant["id"], "reviewing" if recent else "offline")
        return result

    async def maintain(self):
        while True:
            await asyncio.sleep(3600)
            if not self.failed:
                try:
                    await self._run(self._catalog.maintain)
                except OSError:
                    pass  # The failed catalog stays unavailable until restart.

    async def ready(self):
        try:
            return await self._run(self._catalog.ready)
        except OSError:
            return False

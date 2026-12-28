"""S1 storage experiment. One serialized writer per throwaway work directory."""
import difflib
import hashlib
import json
import os
import sqlite3
from pathlib import Path

import pygit2 as git

git.settings.enable_fsync_gitdir(True)
ROOT = Path(__file__).resolve().parents[2]
TEMP = ROOT / ".local" / "s1"
POLICY = json.loads(Path(__file__).with_name("protocol.json").read_text())
LIMIT = POLICY["max_ms"]


class Conflict(Exception):
    pass


class Damaged(Exception):
    pass


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def patch(before, edits):
    for start, end, replacement in reversed(edits):
        before = before[:start] + replacement + before[end:]
    return before


SCHEMA = """
CREATE TABLE IF NOT EXISTS objects(key TEXT PRIMARY KEY, body TEXT);
CREATE TABLE IF NOT EXISTS branches(name TEXT PRIMARY KEY, tip INTEGER, oid TEXT);
INSERT OR IGNORE INTO branches VALUES ('main',0,NULL);
CREATE TABLE IF NOT EXISTS versions(
 id INTEGER PRIMARY KEY, branch TEXT, ch INTEGER, number INTEGER, parent INTEGER,
 key TEXT, origin TEXT, UNIQUE(branch,ch,number));
CREATE TABLE IF NOT EXISTS heads(
 branch TEXT, ch INTEGER, version INTEGER REFERENCES versions, PRIMARY KEY(branch,ch));
-- One event per user mutation, including restore. 'base' points to the previous
-- work snapshot; a proposal can refer to that event without a copy of the text.
CREATE TABLE IF NOT EXISTS events(
 id INTEGER PRIMARY KEY, base INTEGER, branch TEXT, ch INTEGER,
 version INTEGER REFERENCES versions, oid TEXT, request TEXT UNIQUE, fingerprint TEXT);
CREATE TABLE IF NOT EXISTS tasks(
 event INTEGER PRIMARY KEY REFERENCES events, stale_from INTEGER, state TEXT);
CREATE TABLE IF NOT EXISTS proposals(
 id TEXT PRIMARY KEY, branch TEXT, basis INTEGER, status TEXT);
CREATE TABLE IF NOT EXISTS pending(branch TEXT, ch INTEGER, old TEXT, new TEXT, request TEXT);
CREATE TABLE IF NOT EXISTS metadata(kind TEXT, id TEXT, data TEXT, PRIMARY KEY(kind,id));
"""


def filename(ch):
    return f"{ch // 32:04d}/{ch:06d}.md"


class Store:
    def __init__(self, folder, backend, fault=lambda stage: None):
        self.folder = Path(folder).resolve()
        check(self.folder.is_relative_to(TEMP.resolve()) and backend in ("A", "B"), folder)
        self.folder.mkdir(parents=True, exist_ok=True)
        self.fault = fault
        self.reads = 0
        self.db = sqlite3.connect(self.folder / "work.db")
        self.sql = self.db.execute
        self.sql("pragma foreign_keys=ON")
        check(self.one("pragma journal_mode=WAL") == "wal", "WAL")
        self.sql("pragma synchronous=FULL")
        self.db.executescript(SCHEMA)
        self.repo = None
        self.live = self.folder / "markdown"
        if backend == "B":
            path = self.folder / "book.git"
            if not path.exists() and not self.one("select count(*) from events"):
                git.init_repository(path, bare=True, initial_head="main").free()
            if not (path / "HEAD").is_file():
                raise Damaged(f"{folder.name}: missing repository")
            self.repo = git.Repository(path)
            self.recover()
        try:
            self.audit()
        except Exception:
            self.close()
            raise

    def one(self, query, *args):
        row = self.sql(query, args).fetchone()
        return row[0] if row else None

    def close(self):
        if self.repo is not None:
            self.repo.free()
        self.db.close()

    def ref(self, branch):
        name = "refs/heads/" + branch
        return str(self.repo.references[name].target) if name in self.repo.references else None

    def check_ref(self, branch, oid):
        if self.repo is not None and self.ref(branch) != oid:
            raise Damaged(f"{self.folder.name}/{branch}: expected commit {oid}")

    def blob(self, oid, ch):
        try:
            return self.repo[oid].tree[filename(ch)].data.decode()
        except (KeyError, ValueError, git.GitError) as err:
            raise Damaged(f"{self.folder.name}/{ch}: commit {oid}") from err

    def materialize(self, ch, text):
        path = self.live / filename(ch)
        if text is None:
            path.unlink(missing_ok=True)
            return
        path.parent.mkdir(exist_ok=True, parents=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_bytes(text.encode())
        tmp.replace(path)

    def recover(self):
        # SQLite is the visibility boundary. A ref moved without a receipt is
        # reverted only if it still matches our own pending write.
        for branch, ch, old, new, request in self.sql("select * from pending").fetchall():
            current = self.ref(branch)
            committed = self.one("select oid from events where request=?", request)
            target = self.one("select oid from branches where name=?", branch)
            if current not in (old, new) or target != (new if committed else old):
                raise Damaged(f"{self.folder.name}/{branch}: divergent {request}")
            if branch == "main":
                path = self.live / filename(ch)
                original = self.blob(old, ch) if old and filename(ch) in self.repo[old].tree else None
                proposed = self.blob(new, ch)
                disk = path.read_bytes().decode() if path.exists() else None
                if disk not in (original, proposed):
                    raise Damaged(f"{self.folder.name}/{ch}: external edit during {request}")
                self.materialize(ch, proposed if committed else original)
            if current != target:
                if target:
                    self.repo.references["refs/heads/" + branch].set_target(target)
                else:
                    self.repo.references.delete("refs/heads/" + branch)
            with self.db:
                self.sql("delete from pending where request=?", (request,))

    def audit(self):
        for b, oid in self.sql("select name,oid from branches"):
            self.check_ref(b, oid)
        for b, ch, vid in self.sql("select branch,ch,version from heads"):
            body = self.read(vid)
            if self.repo is not None:
                oid = self.one("select oid from branches where name=?", b)
                if self.blob(oid, ch) != body:
                    raise Damaged(f"{self.folder.name}/{b}/{ch}: {oid} v{vid}")
                if b == "main":
                    path = self.live / filename(ch)
                    if not path.exists() or path.read_bytes() != body.encode():
                        raise Damaged(f"{self.folder.name}/{ch}: external edit v{vid}")

    def head(self, ch, branch="main"):
        return self.one("select version from heads where branch=? and ch=?", branch, ch)

    def read(self, vid):
        ch, key, oid = self.sql("select ch,key,origin from versions where id=?", (vid,)).fetchone()
        self.reads += 1
        text = self.blob(oid, ch) if oid else self.one("select body from objects where key=?", key)
        if text is None or digest(text) != key:
            raise Damaged(f"{self.folder.name}/{ch}: missing or damaged v{vid}")
        return text

    def diff(self, start, end):
        a, b = self.read(start), self.read(end)
        return [(i, j, b[k:l]) for op, i, j, k, l in
                difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
                if op != "equal"]

    def git_prepare(self, branch, old, ch, text, request):
        r = self.repo
        directory, name = filename(ch).split("/")
        prior = r[old] if old else None
        root = r.TreeBuilder(prior.tree) if prior else r.TreeBuilder()
        sub = (r.TreeBuilder(prior.tree[directory])
               if prior and directory in prior.tree else r.TreeBuilder())
        sub.insert(name, r.create_blob(text.encode()), git.GIT_FILEMODE_BLOB)
        root.insert(directory, sub.write(), git.GIT_FILEMODE_TREE)
        author = git.Signature("S1", "s1@example.invalid", 1700000000, 0)
        new = r.create_commit(None, author, author, request, root.write(),
                              [prior.id] if prior else [])
        with self.db:
            self.sql("insert into pending values (?,?,?,?,?)", (branch, ch, old, str(new), request))
        self.fault("journal")
        self.check_ref(branch, old)
        if old:
            r.references["refs/heads/" + branch].set_target(new)
        else:
            r.references.create("refs/heads/" + branch, new)
        self.fault("git")
        if branch == "main":
            self.materialize(ch, text)
        return str(new)

    def save(self, request, ch, expected, text=None, *, branch="main", restore=None, proposal=None):
        self.fault("before")
        if not isinstance(ch, int) or ch <= 0 or (text is None) == (restore is None):
            raise ValueError("invalid chapter or body")
        fingerprint = digest(json.dumps([branch, ch, expected, text, restore, proposal]))
        receipt = self.sql("select version,fingerprint from events where request=?", (request,)).fetchone()
        if receipt:
            if receipt[1] != fingerprint:
                raise Conflict("request")
            return receipt[0]
        base, oid = self.sql("select tip,oid from branches where name=?", (branch,)).fetchone()
        self.check_ref(branch, oid)
        if expected != self.head(ch, branch):
            raise Conflict("version")
        if proposal:
            row = self.sql("select branch,basis,status from proposals where id=?", (proposal,)).fetchone()
            if row != (branch, base, "pending"):
                raise Conflict("source")
        if restore is not None:
            if not self.one("select 1 from versions where ch=? and id=? and branch=?", ch, restore, branch):
                raise Conflict("restore")
            text = self.read(restore)
        key = digest(text)
        if self.repo is not None:
            if branch == "main":
                path = self.live / filename(ch)
                disk = path.read_bytes().decode() if path.exists() else None
                if disk != (self.read(expected) if expected else None):
                    raise Damaged(f"{self.folder.name}/{ch}: unexpected Markdown v{expected}")
            oid = self.git_prepare(branch, oid, ch, text, request)
        with self.db:
            if restore is None:
                if not oid:
                    self.sql("insert or ignore into objects values (?,?)", (key, text))
                number = self.one("select max(number) from versions where branch=? and ch=?", branch, ch)
                vid = self.sql("insert into versions values (NULL,?,?,?,?,?,?)",
                               (branch, ch, (number or 0) + 1, expected, key, oid)).lastrowid
            else:
                vid = restore
            self.sql("insert or replace into heads values (?,?,?)", (branch, ch, vid))
            self.fault("transaction")
            event = self.sql("insert into events values (NULL,?,?,?,?,?,?,?)",
                             (base, branch, ch, vid, oid, request, fingerprint)).lastrowid
            self.sql("insert into tasks values (?,?,'pending')", (event, ch))
            self.sql("update branches set tip=?,oid=? where name=?", (event, oid, branch))
            if proposal:
                self.sql("update proposals set status='accepted' where id=?", (proposal,))
        self.fault("committed")
        if oid:
            with self.db:
                self.sql("delete from pending where request=?", (request,))
        self.fault("before_reply")
        return vid

    def fork(self, branch, base):
        # S1 only forks a mainline prefix, and addresses branches by name.
        check(branch in ("death", "escape", "survival"), branch)
        oid = self.one("select oid from events where id=? and branch='main'", base)
        if self.repo is not None:
            self.repo.references.create("refs/heads/" + branch, git.Oid(hex=oid))
        with self.db:
            self.sql("insert into branches values (?,?,?)", (branch, base, oid))
            self.sql("""insert into heads select ?, ch, version from events where id in
                     (select max(id) from events where branch='main' and id<=? group by ch)""",
                     (branch, base))

    def meta(self, kind, ident, value):
        with self.db:
            self.sql("insert or replace into metadata values (?,?,?)",
                     (kind, ident, json.dumps(value, ensure_ascii=False)))

    def get(self, kind, ident):
        value = self.one("select data from metadata where kind=? and id=?", kind, ident)
        return json.loads(value) if value is not None else None

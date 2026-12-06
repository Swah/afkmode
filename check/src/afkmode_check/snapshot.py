"""Working-tree and commit snapshots: which files exist, their identity, and the text of content files."""
from __future__ import annotations

import hashlib
from dataclasses import dataclass
from fnmatch import fnmatchcase
from pathlib import Path

from .gitutil import digest, git, json_bytes
from .model import CheckError


@dataclass(frozen=True)
class Scope:
    """fnmatch globs against project-relative paths (``*`` also matches ``/``)."""
    inputs: tuple[str, ...]
    exclude: tuple[str, ...]
    content: tuple[str, ...]

    def selected(self, path: str) -> bool:
        if any(fnmatchcase(path, p) for p in self.exclude):
            return False
        return any(fnmatchcase(path, p) for p in self.inputs)

    def is_content(self, path: str) -> bool:
        return any(fnmatchcase(path, p) for p in self.content)

    def identity(self) -> str:
        return digest(json_bytes([self.inputs, self.exclude, self.content]))


@dataclass
class Snapshot:
    root: str
    scope: str
    files: dict   # path -> content digest (content files) / file digest or "" (others)
    source: dict  # path -> normalized text, content files only


def decoded(data: bytes) -> str:
    return data.decode("utf-8-sig", "replace").replace("\r\n", "\n")


def hash_file(path: Path) -> str:
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(block)
    return sha.hexdigest()


def working_snapshot(root: Path, scope: Scope, hash_assets: bool = True) -> Snapshot:
    """Effective work tree: tracked, staged, unstaged and untracked (not ignored) files."""
    files, source = {}, {}
    listing = git(root, "ls-files", "-z", "--cached", "--others", "--exclude-standard")
    for path in sorted(set(listing.decode("utf-8", "replace").split("\0")) - {""}):
        if not scope.selected(path):
            continue
        file = root / path
        if not file.is_file():
            continue
        if file.is_symlink() or not file.resolve().is_relative_to(root):
            raise CheckError("setup", f"Project input points outside the checkout: {path}")
        if scope.is_content(path):
            source[path] = decoded(file.read_bytes())
            files[path] = digest(source[path].encode())
        else:
            files[path] = hash_file(file) if hash_assets else ""
    return Snapshot(str(root), scope.identity(), files, source)


def resolve_commit(root: Path, ref: str) -> str:
    return git(root, "rev-parse", "--verify", "--end-of-options", ref + "^{commit}").decode().strip()


def commit_snapshot(root: Path, scope: Scope, base: str) -> Snapshot:
    base = resolve_commit(root, base)
    files, source, objects = {}, {}, {}
    for entry in git(root, "ls-tree", "-r", "-z", base).decode("utf-8", "replace").split("\0"):
        if not entry:
            continue
        fields, path = entry.split("\t", 1)
        mode, kind, oid = fields.split()
        if kind != "blob" or not scope.selected(path):
            continue
        if mode == "120000":
            raise CheckError("baseline", f"Baseline project input is a symlink: {path}")
        objects[path] = oid
    # Non-content inputs use Git's blob identity. Content files are read in one request so that
    # line endings are compared in the same representation as the work tree.
    paths = [p for p in objects if scope.is_content(p)]
    if paths:
        batch = git(root, "cat-file", "--batch", stdin="".join(objects[p] + "\n" for p in paths).encode())
        offset = 0
        for path in paths:
            end = batch.index(b"\n", offset)
            oid, kind, count = batch[offset:end].decode().split()
            if oid != objects[path] or kind != "blob":
                raise CheckError("baseline", f"Cannot read baseline source {path}")
            offset = end + 1 + int(count)
            source[path] = decoded(batch[end + 1:offset])
            files[path] = digest(source[path].encode())
            offset += 1
    for path in objects.keys() - source.keys():
        files[path] = objects[path]
    return Snapshot(str(root), scope.identity(), files, source)


def materialize(snapshot: Snapshot, dest: Path) -> None:
    """Write a snapshot as a folder: content files with their text, other files as empty placeholders.

    Providers that run against the baseline can therefore list files and read content files.
    """
    dest = dest.resolve()
    for path in snapshot.files:
        target = (dest / path).resolve()
        if not target.is_relative_to(dest):
            raise CheckError("baseline", f"Unsafe path in baseline: {path}")
        target.parent.mkdir(parents=True, exist_ok=True)
        if path in snapshot.source:
            target.write_bytes(snapshot.source[path].encode("utf-8"))
        else:
            target.write_bytes(b"")

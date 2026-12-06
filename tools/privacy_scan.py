#!/usr/bin/env python3
"""Privacy scanner for afkmode: secrets, personal paths, emails, private denylist.

Exit codes: 0 clean, 1 findings, 2 usage error.
Lines containing the marker "privacy-scan: allow" are skipped.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Iterable, NamedTuple

ALLOW_MARKER = "privacy-scan: allow"

SECRET_PATTERNS = [
    ("github-token", re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{22,})")),
    ("aws-access-key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("private-key", re.compile(r"-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----")),
    ("slack-token", re.compile(r"\bxox[abpr]-[A-Za-z0-9-]{10,}")),
    ("anthropic-key", re.compile(r"\bsk-ant-[A-Za-z0-9_-]{10,}")),
    ("openai-key", re.compile(r"\bsk-(?:proj-)?[A-Za-z0-9_-]{20,}")),
    ("google-api-key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}")),
]

_NAME = r"([A-Za-z0-9._-]+)"
PATH_PATTERNS = [
    re.compile(r"[A-Za-z]:[\\/]+Users[\\/]+" + _NAME),
    re.compile(r"(?<![A-Za-z0-9_.:\\/-])/home/" + _NAME + r"/"),
    re.compile(r"(?<![A-Za-z0-9_.:\\/-])/Users/" + _NAME + r"/"),
]
PLACEHOLDER_NAMES = {
    "you", "user", "username", "example", "name", "me", "yourname", "your-name",
    "public", "default", "all users", "runner", "runneradmin",
}

EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)")
ALLOWED_EMAIL_DOMAINS = ("example.com", "example.org", "example.net")


class Finding(NamedTuple):
    path: str
    line: int
    kind: str
    match: str


def redact(value: str) -> str:
    if len(value) <= 8:
        return value[:1] + "***"
    return value[:4] + "***" + value[-2:]


def is_noreply(email: str) -> bool:
    e = email.lower()
    return e.endswith("@users.noreply.github.com") or e == "noreply@anthropic.com"


def email_allowed(email: str, domain: str) -> bool:
    d = domain.lower()
    if is_noreply(email):
        return True
    if d.endswith(".invalid") or d == "invalid":
        return True
    return any(d == a or d.endswith("." + a) for a in ALLOWED_EMAIL_DOMAINS)


def compile_denylist(terms: Iterable[str]):
    out = []
    for t in terms:
        t = t.strip()
        if not t:
            continue
        out.append((t, re.compile(r"(?<![A-Za-z0-9_])" + re.escape(t) + r"(?![A-Za-z0-9_])", re.I)))
    return out


def scan_text(name: str, text: str, denylist=()) -> list[Finding]:
    findings: list[Finding] = []
    for lineno, line in enumerate(text.splitlines(), 1):
        if ALLOW_MARKER in line:
            continue
        for kind, rx in SECRET_PATTERNS:
            for m in rx.finditer(line):
                findings.append(Finding(name, lineno, "secret:" + kind, redact(m.group(0))))
        for rx in PATH_PATTERNS:
            for m in rx.finditer(line):
                if m.group(1).lower() in PLACEHOLDER_NAMES:
                    continue
                findings.append(Finding(name, lineno, "personal-path", redact(m.group(0))))
        for m in EMAIL_RE.finditer(line):
            if not email_allowed(m.group(0), m.group(1)):
                findings.append(Finding(name, lineno, "email", redact(m.group(0))))
        for term, rx in denylist:
            if rx.search(line):
                findings.append(Finding(name, lineno, "denylist", term[:1] + "***"))
    return findings


def is_binary(data: bytes) -> bool:
    return b"\0" in data[:8000]


def scan_bytes(name: str, data: bytes, denylist=()) -> list[Finding]:
    if is_binary(data):
        return []
    return scan_text(name, data.decode("utf-8", errors="replace"), denylist)


def git(*args: str, cwd: str | None = None) -> bytes:
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True)
    if r.returncode != 0:
        raise RuntimeError("git %s failed: %s" % (" ".join(args), r.stderr.decode(errors="replace").strip()))
    return r.stdout


def split_z(raw: bytes) -> list[str]:
    return [p.decode("utf-8", errors="replace") for p in raw.split(b"\0") if p]


def scan_files(root: Path, names: list[str], denylist) -> list[Finding]:
    out: list[Finding] = []
    for n in names:
        p = root / n
        if p.is_file():
            out.extend(scan_bytes(n, p.read_bytes(), denylist))
    return out


def scan_staged(root: Path, denylist) -> list[Finding]:
    names = split_z(git("diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z", cwd=str(root)))
    out: list[Finding] = []
    for n in names:
        out.extend(scan_bytes(n, git("show", ":" + n, cwd=str(root)), denylist))
    return out


def scan_commits(root: Path, rng: str, denylist) -> list[Finding]:
    raw = git("log", "--format=%H%x1f%ae%x1f%ce%x1f%B%x1e", rng, cwd=str(root)).decode("utf-8", errors="replace")
    out: list[Finding] = []
    for rec in raw.split("\x1e"):
        rec = rec.strip("\n")
        if not rec.strip():
            continue
        sha, ae, ce, body = (rec.split("\x1f", 3) + ["", "", "", ""])[:4]
        label = "commit:" + sha.strip()[:7]
        for role, email in (("author", ae), ("committer", ce)):
            if not is_noreply(email.strip()):
                out.append(Finding(label, 0, "commit-%s-email" % role, redact(email.strip())))
        out.extend(scan_text(label, body, denylist))
    return out


def read_denylist_file(path: str) -> list[str]:
    terms = []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            terms.append(line)
    return terms


def default_profile_path() -> Path:
    env = os.environ.get("AFKMODE_PROFILE")
    if env:
        return Path(env)
    if os.name == "nt":
        base = os.environ.get("APPDATA") or str(Path.home() / "AppData" / "Roaming")
        return Path(base) / "afkmode" / "profile.yml"
    base = os.environ.get("XDG_CONFIG_HOME") or str(Path.home() / ".config")
    return Path(base) / "afkmode" / "profile.yml"


def _simple_denylist(text: str) -> list[str]:
    terms: list[str] = []
    in_privacy = in_deny = False
    for raw in text.splitlines():
        line = raw.split(" #", 1)[0].rstrip()
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        s = line.strip()
        if indent == 0:
            in_privacy = s.startswith("privacy:")
            in_deny = False
        elif in_privacy and s.startswith("denylist:"):
            in_deny = True
        elif in_privacy and in_deny and s.startswith("-"):
            item = s[1:].strip().strip("'\"")
            if item:
                terms.append(item)
        elif in_privacy and not s.startswith("-"):
            in_deny = False
    return terms


def read_profile_denylist() -> list[str] | None:
    path = default_profile_path()
    if not path.is_file():
        return None
    text = path.read_text(encoding="utf-8")
    try:
        import yaml  # type: ignore

        data = yaml.safe_load(text) or {}
        items = ((data.get("privacy") or {}).get("denylist")) or []
        return [str(i) for i in items]
    except ImportError:
        return _simple_denylist(text)
    except Exception:
        return _simple_denylist(text)


def repo_root() -> Path:
    try:
        return Path(git("rev-parse", "--show-toplevel").decode().strip())
    except RuntimeError:
        return Path.cwd()


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="afkmode privacy scanner")
    ap.add_argument("paths", nargs="*", help="files or directories to scan")
    ap.add_argument("--all", action="store_true", help="scan every tracked file")
    ap.add_argument("--staged", action="store_true", help="scan staged file contents")
    ap.add_argument("--commits", metavar="RANGE", help="check commit emails and messages in a git range")
    ap.add_argument("--denylist", metavar="FILE", help="file with one denylist term per line")
    ap.add_argument("--profile-denylist", action="store_true", help="read privacy.denylist from the user profile")
    args = ap.parse_args(argv)

    if not (args.paths or args.all or args.staged or args.commits):
        ap.error("nothing to scan: give paths, --all, --staged or --commits")

    terms: list[str] = []
    if args.denylist:
        try:
            terms += read_denylist_file(args.denylist)
        except OSError as e:
            print("error: cannot read denylist: %s" % e, file=sys.stderr)
            return 2
    if args.profile_denylist:
        prof = read_profile_denylist()
        if prof is None:
            print("note: no user profile found; skipping profile denylist")
        else:
            terms += prof
    denylist = compile_denylist(terms)

    findings: list[Finding] = []
    try:
        root = repo_root()
        if args.all:
            findings += scan_files(root, split_z(git("ls-files", "-z", cwd=str(root))), denylist)
        if args.staged:
            findings += scan_staged(root, denylist)
        if args.commits:
            findings += scan_commits(root, args.commits, denylist)
    except RuntimeError as e:
        print("error: %s" % e, file=sys.stderr)
        return 2
    for p in args.paths:
        pp = Path(p)
        if pp.is_dir():
            for f in sorted(x for x in pp.rglob("*") if x.is_file() and ".git" not in x.parts):
                findings += scan_bytes(str(f), f.read_bytes(), denylist)
        elif pp.is_file():
            findings += scan_bytes(str(pp), pp.read_bytes(), denylist)
        else:
            print("error: no such path: %s" % p, file=sys.stderr)
            return 2

    for f in findings:
        print("%s:%d: %s: %s" % (f.path, f.line, f.kind, f.match))
    if findings:
        print("privacy scan: %d finding(s)" % len(findings), file=sys.stderr)
        return 1
    print("privacy scan: clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())

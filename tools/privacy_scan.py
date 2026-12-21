#!/usr/bin/env python3
"""Privacy scanner for afkmode: secrets, personal paths, emails, private denylist.

Exit codes: 0 clean, 1 findings, 2 usage error.
Lines containing the marker "privacy-scan: allow" are skipped.
"""
from __future__ import annotations

import argparse
import hashlib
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
_NAME_LOOK = r"(?![A-Za-z0-9._-])"
# Personal-profile style paths (the captured group is the account name).
PATH_PATTERNS = [
    # Windows: C:\Users\bob, c:/users/bob, file:///C:/Users/bob  # privacy-scan: allow
    re.compile(r"(?<![A-Za-z0-9_])[A-Za-z]:[\\/]+Users[\\/]+" + _NAME, re.I),
    # Git Bash (/c/Users/bob) and WSL (/mnt/c/Users/bob)  # privacy-scan: allow
    re.compile(r"(?<![A-Za-z0-9_.:\\/-])(?:/mnt)?/[A-Za-z]/Users/+" + _NAME, re.I),
    # Linux / macOS, including at end of line or before a closing quote
    re.compile(r"(?<![A-Za-z0-9_.:\\/-])/home/+" + _NAME),
    re.compile(r"(?<![A-Za-z0-9_.:\\/-])/Users/+" + _NAME),
]
PLACEHOLDER_NAMES = {
    "you", "user", "username", "example", "name", "me", "yourname", "your-name",
    "public", "default", "all users", "runner", "runneradmin",
}

# Any absolute drive path with a real-looking first segment, and UNC paths.
DRIVE_RE = re.compile(r"(?<![A-Za-z0-9_])[A-Za-z]:[\\/]+([A-Za-z0-9_.$@()-]{2,})")
UNC_RE = re.compile(r"(?<![A-Za-z0-9_.:\\/$-])\\\\([A-Za-z0-9_.$-]{2,})\\([A-Za-z0-9_.$-]{2,})")
GENERIC_DRIVE_SEGMENTS = {
    "windows", "program", "programdata", "path", "example", "examples", "foo", "bar",
    "baz", "temp", "tmp", "dir", "folder", "project", "repo", "work", "a", "your",
    "users",  # handled (with placeholder names) by PATH_PATTERNS
}
GENERIC_UNC_NAMES = {
    "server", "servername", "host", "hostname", "example", "localhost", "computer",
    "machine", "pc", "share", "sharename", "path", "foo", "bar",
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


def redact_heavy(value: str) -> str:
    """First character plus length only; used for emails, paths, names and denylist terms."""
    return "%s***[len=%d]" % (value[:1], len(value))


def is_noreply(email: str) -> bool:
    e = email.lower()
    return e.endswith("@users.noreply.github.com") or e in ("noreply@anthropic.com", "noreply@github.com")


def is_reserved(domain: str) -> bool:
    """The reserved .invalid domain (RFC 2606) can never be a real person's address (a tool's identity)."""
    d = domain.lower()
    return d.endswith(".invalid") or d == "invalid"


def email_allowed(email: str, domain: str) -> bool:
    if is_noreply(email) or is_reserved(domain):
        return True
    d = domain.lower()
    return any(d == a or d.endswith("." + a) for a in ALLOWED_EMAIL_DOMAINS)


def compile_denylist(terms: Iterable[str]):
    out = []
    for t in terms:
        t = t.strip()
        if not t:
            continue
        out.append((t, re.compile(r"(?<![A-Za-z0-9_])" + re.escape(t) + r"(?![A-Za-z0-9_])", re.I)))
    return out


def _path_findings(name: str, lineno: int, line: str) -> list[Finding]:
    out: list[Finding] = []
    for rx in PATH_PATTERNS:
        for m in rx.finditer(line):
            if m.group(1).lower() in PLACEHOLDER_NAMES:
                continue
            out.append(Finding(name, lineno, "personal-path", redact_heavy(m.group(0))))
    for m in DRIVE_RE.finditer(line):
        seg = m.group(1).lower()
        if seg in GENERIC_DRIVE_SEGMENTS:
            continue
        out.append(Finding(name, lineno, "absolute-path", redact_heavy(m.group(0))))
    for m in UNC_RE.finditer(line):
        if m.group(1).lower() in GENERIC_UNC_NAMES or m.group(2).lower() in GENERIC_UNC_NAMES:
            continue
        out.append(Finding(name, lineno, "unc-path", redact_heavy(m.group(0))))
    return out


def scan_text(name: str, text: str, denylist=()) -> list[Finding]:
    findings: list[Finding] = []
    for lineno, line in enumerate(text.splitlines(), 1):
        if ALLOW_MARKER in line:
            continue
        for kind, rx in SECRET_PATTERNS:
            for m in rx.finditer(line):
                findings.append(Finding(name, lineno, "secret:" + kind, redact(m.group(0))))
        findings.extend(_path_findings(name, lineno, line))
        for m in EMAIL_RE.finditer(line):
            if not email_allowed(m.group(0), m.group(1)):
                findings.append(Finding(name, lineno, "email", redact_heavy(m.group(0))))
        for term, rx in denylist:
            for m in rx.finditer(line):
                findings.append(Finding(name, lineno, "denylist", redact_heavy(m.group(0))))
    return findings


def name_label(path: str) -> str:
    return "<filename:%s>" % hashlib.sha1(path.encode("utf-8", errors="replace")).hexdigest()[:8]


def scan_name(path: str, denylist=()) -> list[Finding]:
    """Check a tracked file name (path) the same way as content; the name itself is never printed."""
    return scan_text(name_label(path), path.replace("\\", "/"), denylist)


def labelled(path: str, denylist=()) -> tuple[str, list[Finding]]:
    """Return (label for content findings, name findings): a flagged name is shown only as a hash."""
    nf = scan_name(path, denylist)
    return (name_label(path) if nf else path), nf


def decode_text(data: bytes) -> str | None:
    """Decode text (UTF-8, or UTF-16/UTF-8 with BOM); None for truly binary data."""
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        try:
            return data.decode("utf-16")
        except UnicodeDecodeError:
            return data.decode("utf-16", errors="replace")
    if data.startswith(b"\xef\xbb\xbf"):
        return data[3:].decode("utf-8", errors="replace")
    if b"\0" in data[:8000]:
        return None
    return data.decode("utf-8", errors="replace")


def is_binary(data: bytes) -> bool:
    return decode_text(data) is None


def scan_bytes(name: str, data: bytes, denylist=(), stats: dict | None = None) -> list[Finding]:
    text = decode_text(data)
    if text is None:
        if stats is not None:
            stats["binary"] = stats.get("binary", 0) + 1
        return []
    return scan_text(name, text, denylist)


def git(*args: str, cwd: str | None = None) -> bytes:
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True)
    if r.returncode != 0:
        raise RuntimeError("git %s failed" % (args[0] if args else ""))
    return r.stdout


def split_z(raw: bytes) -> list[str]:
    return [p.decode("utf-8", errors="replace") for p in raw.split(b"\0") if p]


def scan_files(root: Path, names: list[str], denylist, stats: dict | None = None) -> list[Finding]:
    out: list[Finding] = []
    for n in names:
        label, nf = labelled(n, denylist)
        out.extend(nf)
        p = root / n
        if p.is_file():
            out.extend(scan_bytes(label, p.read_bytes(), denylist, stats))
    return out


def scan_staged(root: Path, denylist, stats: dict | None = None) -> list[Finding]:
    names = split_z(git("diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z", cwd=str(root)))
    out: list[Finding] = []
    for n in names:
        label, nf = labelled(n, denylist)
        out.extend(nf)
        out.extend(scan_bytes(label, git("show", ":" + n, cwd=str(root)), denylist, stats))
    return out


RANGE_FLAGS = {"--not", "--remotes", "--branches", "--tags"}


def range_args(rng: str) -> list[str]:
    """Split a range spec; only a few harmless git-log flags are accepted besides revisions."""
    toks = rng.split()
    for t in toks:
        if t.startswith("-") and t not in RANGE_FLAGS:
            raise RuntimeError("unsupported option in range: %s" % t)
    return toks


def check_identity(label: str, role: str, name: str, email: str, denylist) -> list[Finding]:
    """A commit identity's email must be a noreply or a reserved (.invalid) address; its name is checked against
    the private denylist (put your real name there)."""
    out: list[Finding] = []
    name, email = name.strip(), email.strip()
    if email and not (is_noreply(email) or is_reserved(email.rsplit("@", 1)[-1])):
        out.append(Finding(label, 0, "commit-%s-email" % role, redact_heavy(email)))
    if name and any(rx.search(name) for _, rx in denylist):
        out.append(Finding(label, 0, "commit-%s-name-denylist" % role, redact_heavy(name)))
    return out


def scan_identity(denylist) -> list[Finding]:
    """Check the author and committer git would record right now, before a commit makes them public."""
    out: list[Finding] = []
    for role in ("author", "committer"):
        ident = git("var", "GIT_%s_IDENT" % role.upper()).decode("utf-8", errors="replace")
        name, _, rest = ident.partition("<")
        out.extend(check_identity("git-identity", role, name, rest.partition(">")[0], denylist))
    if any(f.kind.endswith("-email") for f in out):
        print("Commits here would publish a private email. Use your GitHub noreply address (github.com/settings/emails):\n"
              '  git config user.email "<id>+<username>@users.noreply.github.com"', file=sys.stderr)
    return out


def scan_commits(root: Path, rng: str, denylist) -> list[Finding]:
    args = range_args(rng)
    fmt = "--format=%H%x1f%an%x1f%ae%x1f%cn%x1f%ce%x1f%B%x1e"
    raw = git("log", fmt, *args, "--", cwd=str(root)).decode("utf-8", errors="replace")
    out: list[Finding] = []
    for rec in raw.split("\x1e"):
        rec = rec.strip("\n")
        if not rec.strip():
            continue
        sha, an, ae, cn, ce, body = (rec.split("\x1f", 5) + [""] * 6)[:6]
        label = "commit:" + sha.strip()[:7]
        out.extend(check_identity(label, "author", an, ae, denylist))
        out.extend(check_identity(label, "committer", cn, ce, denylist))
        out.extend(scan_text(label, body, denylist))
    out.extend(scan_tags(root, args, denylist))
    return out


def scan_tags(root: Path, args: list[str], denylist) -> list[Finding]:
    in_range = set(git("rev-list", *args, "--", cwd=str(root)).decode().split())
    if not in_range:
        return []
    fmt = "%(objecttype)%1f%(*objectname)%1f%(taggername)%1f%(taggeremail)%1f%(contents)%1e"
    raw = git("for-each-ref", "--format=" + fmt, "refs/tags", cwd=str(root)).decode("utf-8", errors="replace")
    out: list[Finding] = []
    for i, rec in enumerate(raw.split("\x1e")):
        rec = rec.strip("\n")
        if not rec.strip():
            continue
        otype, target, tname, temail, body = (rec.split("\x1f", 4) + [""] * 5)[:5]
        if otype.strip() != "tag" or target.strip() not in in_range:
            continue
        label = "tag:%s" % target.strip()[:7]
        temail = temail.strip().strip("<>")
        out.extend(check_identity(label, "tagger", tname, temail, denylist))
        out.extend(scan_text(label, body, denylist))
    return out


def comment_char() -> str:
    r = subprocess.run(["git", "config", "--get", "core.commentChar"], capture_output=True)
    v = r.stdout.decode("utf-8", errors="replace").strip() if r.returncode == 0 else ""
    return v if v and v != "auto" else "#"


def message_lines(text: str, cc: str) -> list[str]:
    """Lines git would keep: cut at the scissors line; drop comment lines only for an editor template."""
    lines = text.splitlines()
    scissors = cc + " ------------------------ >8 ------------------------"
    if scissors in lines:
        lines = lines[: lines.index(scissors)]
    if any(ln.startswith(cc + " Please enter the commit message") for ln in lines):
        lines = [ln for ln in lines if not ln.startswith(cc)]
    return lines


def scan_message_file(path: str, denylist) -> list[Finding]:
    """Scan a commit message file, honouring core.commentChar and the scissors line."""
    text = decode_text(Path(path).read_bytes()) or ""
    return scan_text("commit-message", "\n".join(message_lines(text, comment_char())), denylist)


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


def scan_path_file(f: Path, denylist, stats) -> list[Finding]:
    try:
        rel = os.path.relpath(str(f))
    except ValueError:  # different drive
        rel = f.name
    label, nf = labelled(rel, denylist)
    try:
        data = f.read_bytes()
    except OSError:
        raise RuntimeError("cannot read an input file")
    return nf + scan_bytes(label, data, denylist, stats)


def _binary_note(stats: dict) -> str:
    n = stats.get("binary", 0)
    return " (%d binary file(s) skipped)" % n if n else ""


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="afkmode privacy scanner")
    ap.add_argument("paths", nargs="*", help="files or directories to scan")
    ap.add_argument("--all", action="store_true", help="scan every tracked file")
    ap.add_argument("--staged", action="store_true", help="scan staged file contents")
    ap.add_argument("--commits", metavar="RANGE", help="check commit emails, names, messages and tags in a git range (e.g. A..B or 'SHA --not --remotes')")
    ap.add_argument("--message-file", metavar="FILE", help="scan a commit message file (for the commit-msg hook)")
    ap.add_argument("--identity", action="store_true", help="check the author and committer the next commit would use")
    ap.add_argument("--denylist", metavar="FILE", help="file with one denylist term per line")
    ap.add_argument("--profile-denylist", action="store_true", help="read privacy.denylist from the user profile")
    args = ap.parse_args(argv)

    if not (args.paths or args.all or args.staged or args.commits or args.message_file or args.identity):
        ap.error("nothing to scan: give paths, --all, --staged, --commits, --message-file or --identity")

    terms: list[str] = []
    if args.denylist:
        try:
            terms += read_denylist_file(args.denylist)
        except OSError:
            print("error: cannot read denylist file", file=sys.stderr)
            return 2
    if args.profile_denylist:
        prof = read_profile_denylist()
        if prof is None:
            print("note: no user profile found; skipping profile denylist")
        else:
            terms += prof
    denylist = compile_denylist(terms)

    findings: list[Finding] = []
    stats: dict = {"binary": 0}
    try:
        if args.message_file:
            findings += scan_message_file(args.message_file, denylist)
        if args.identity:
            findings += scan_identity(denylist)
        if args.all or args.staged or args.commits:
            root = repo_root()
        if args.all:
            findings += scan_files(root, split_z(git("ls-files", "-z", cwd=str(root))), denylist, stats)
        if args.staged:
            findings += scan_staged(root, denylist, stats)
        if args.commits:
            findings += scan_commits(root, args.commits, denylist)
    except RuntimeError as e:
        print("error: %s" % e, file=sys.stderr)  # messages are generic by construction
        return 2
    except OSError:
        print("error: cannot read an input file", file=sys.stderr)
        return 2
    for p in args.paths:
        pp = Path(p)
        if pp.is_dir():
            for f in sorted(x for x in pp.rglob("*") if x.is_file() and ".git" not in x.parts):
                findings += scan_path_file(f, denylist, stats)
        elif pp.is_file():
            findings += scan_path_file(pp, denylist, stats)
        else:
            print("error: no such path", file=sys.stderr)
            return 2

    for f in findings:
        print("%s:%d: %s: %s" % (f.path, f.line, f.kind, f.match))
    if findings:
        print("privacy scan: %d finding(s)%s" % (len(findings), _binary_note(stats)), file=sys.stderr)
        return 1
    print("privacy scan: clean" + _binary_note(stats))
    return 0


if __name__ == "__main__":
    sys.exit(main())

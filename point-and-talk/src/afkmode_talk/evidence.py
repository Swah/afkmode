"""Publish a few selected evidence images to a GitHub repo so issues can embed them.

GitHub has no API (and gh has no command) for the drag-and-drop "user-attachments" upload used by the web UI.
The durable, authorised alternative used here: commit the images, through the GitHub API, to an orphan branch
(default `qa-evidence`) of the same private repository. The branch shares no history with the code branches,
nothing is checked out locally, and the images are visible only to people with access to the repo. Issues embed
them with a blob URL plus `?raw=true`, which GitHub renders inline for signed-in viewers with access.

Creating the branch is a write to the remote: the review skill only calls this in create-issues mode, after the
user approved publishing, and it verifies every uploaded file before printing its URL.
"""

from __future__ import annotations

import base64
import json
import os
import subprocess
from pathlib import Path
from urllib.parse import quote

from .media import CREATE_NO_WINDOW

MAX_BYTES = 5 * 1024 * 1024
ALLOWED = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".mp4"}


TOKEN_NAMES = ("GH_TOKEN", "GITHUB_TOKEN")


def _account_env(repo: str) -> dict:
    """Environment for gh that can see the repo. The active gh account may be a different login, and then
    a private repo just looks missing. Prefer the stored login of the repo's owner, without switching accounts."""
    env = dict(os.environ)
    clean = {k: v for k, v in env.items() if k.upper() not in TOKEN_NAMES}   # they would shadow the stored login
    proc = subprocess.run(["gh", "auth", "token", "--hostname", "github.com", "--user", repo.split("/")[0]],
                          capture_output=True, text=True, encoding="utf-8", env=clean, creationflags=CREATE_NO_WINDOW)
    token = proc.stdout.strip()
    return {**clean, "GH_TOKEN": token} if proc.returncode == 0 and token else env


def _check_repo(repo: str, env: dict) -> None:
    try:
        info = _gh([f"repos/{repo}"], env=env)
    except RuntimeError as exc:
        raise RuntimeError(f"No GitHub login here can see {repo}. Log its owner in with gh auth login. ({exc})") from exc
    if not info.get("private"):
        raise RuntimeError(f"{repo} is public; evidence is published to private repositories only")
    if not info.get("permissions", {}).get("push"):
        raise RuntimeError(f"The GitHub login used for {repo} cannot write to it")


def _gh(args: list[str], payload: dict | None = None, env: dict | None = None) -> dict:
    proc = subprocess.run(["gh", "api", *args] + (["--input", "-"] if payload is not None else []),
                          input=json.dumps(payload) if payload is not None else None, capture_output=True,
                          text=True, encoding="utf-8", env=env, creationflags=CREATE_NO_WINDOW)
    if proc.returncode != 0:
        raise RuntimeError(f"gh api {' '.join(args)} failed: {(proc.stderr or proc.stdout).strip()[:500]}")
    return json.loads(proc.stdout) if proc.stdout.strip() else {}


def _branch_exists(repo: str, branch: str, env: dict) -> bool:
    try:
        _gh([f"repos/{repo}/git/ref/heads/{branch}"], env=env)
        return True
    except RuntimeError as exc:
        if "404" in str(exc) or "Not Found" in str(exc):
            return False
        raise


def _create_orphan_branch(repo: str, branch: str, env: dict) -> None:
    readme = ("# QA evidence\n\nScreenshots and short clips referenced by issues, published by the Point and Talk "
              "review workflow. This branch has no shared history with the code and is never merged.\n")
    blob = _gh([f"repos/{repo}/git/blobs", "-X", "POST"], {"content": readme, "encoding": "utf-8"}, env)
    tree = _gh([f"repos/{repo}/git/trees", "-X", "POST"],
               {"tree": [{"path": "README.md", "mode": "100644", "type": "blob", "sha": blob["sha"]}]}, env)
    commit = _gh([f"repos/{repo}/git/commits", "-X", "POST"],
                 {"message": "Start the QA evidence branch", "tree": tree["sha"], "parents": []}, env)
    _gh([f"repos/{repo}/git/refs", "-X", "POST"], {"ref": f"refs/heads/{branch}", "sha": commit["sha"]}, env)


def publish(repo: str, session_id: str, files: list[Path], branch: str = "qa-evidence") -> list[dict]:
    """Upload files to <branch>:sessions/<session_id>/<name>; return verified URLs and markdown snippets."""
    for f in files:
        if f.suffix.lower() not in ALLOWED:
            raise ValueError(f"{f.name}: only images and short mp4 clips are published")
        if f.stat().st_size > MAX_BYTES:
            raise ValueError(f"{f.name} is larger than 5 MB; publish a frame or a contact sheet instead")
    env = _account_env(repo)
    _check_repo(repo, env)
    if not _branch_exists(repo, branch, env):
        _create_orphan_branch(repo, branch, env)
    results = []
    for f in files:
        path = quote(f"sessions/{session_id}/{f.name}")
        existing = None
        try:
            existing = _gh([f"repos/{repo}/contents/{path}?ref={branch}"], env=env).get("sha")
        except RuntimeError:
            pass
        body = {"message": f"QA evidence {session_id}/{f.name}", "branch": branch,
                "content": base64.b64encode(f.read_bytes()).decode()}
        if existing:
            body["sha"] = existing
        _gh([f"repos/{repo}/contents/{path}", "-X", "PUT"], body, env)
        check = _gh([f"repos/{repo}/contents/{path}?ref={branch}"], env=env)   # verify it is really there
        if check.get("size") != f.stat().st_size:
            raise RuntimeError(f"Uploaded {path} but GitHub reports a different size; not linking it.")
        url = f"https://github.com/{repo}/blob/{branch}/{path}?raw=true"
        md = f"![{f.stem}]({url})" if f.suffix.lower() != ".mp4" else f"[{f.name}]({url})"
        results.append({"file": str(f), "repo_path": path, "url": url, "markdown": md, "verified": True})
    return results

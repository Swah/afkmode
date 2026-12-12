"""File approved Point and Talk issues with native GitHub attachments."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
from contextlib import contextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import urlsplit

from .media import CREATE_NO_WINDOW, timeline
from .sessions import write_json

PENDING = "Evidence upload pending."
FULL_BODY = ("Accept: application/vnd.github.full+json",)
MAX_BYTES = 5 * 1024 * 1024
ALLOWED = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".mp4"}
MIN_GH = (2, 106, 1)
UPGRADE = "Install the latest patched GitHub CLI (2.106.1 or newer), then run gh auth login --hostname github.com --web."
ATTACHMENT = re.compile(r"https://github\.com/user-attachments/assets/[0-9a-fA-F-]+")
ISSUE_URL = re.compile(r"https://github\.com/[^/]+/[^/]+/issues/(\d+)")
REFERENCE = re.compile(r"(!?\[(?:\\.|[^\]\\\n])*\]\()([^()\n]+)(\))")


def _run(args, env=None, payload=None):
    return subprocess.run(["gh", *args], env=env, input=payload, capture_output=True,
                          text=True, encoding="utf-8", creationflags=CREATE_NO_WINDOW)


def gh(args, env=None, payload=None):
    proc = _run(args, env, payload)
    if proc.returncode:
        raise RuntimeError((proc.stderr or proc.stdout).strip() or "GitHub CLI failed")
    return proc.stdout


def check_cli(command="edit"):
    try:
        version = gh(["--version"]).splitlines()[0]
        match = re.match(r"gh version (\d+)\.(\d+)\.(\d+)(?=\s|$)", version)
        if match and tuple(map(int, match.groups())) >= MIN_GH:
            if re.search(r"^\s+--attach\s", gh(["issue", command, "--help"]), re.MULTILINE):
                return version
    except (OSError, RuntimeError, IndexError):
        pass
    raise RuntimeError(UPGRADE)


def api(path, env, *, pages=False, body=None, headers=()):
    args = ["api", "--method", "PATCH" if body is not None else "GET", path]
    for header in headers:
        args += ["-H", header]
    if pages:
        args += ["--paginate", "--slurp"]
    if body is not None:
        args += ["--input", "-"]
    result = json.loads(gh(args, env, json.dumps({"body": body}) if body is not None else None))
    return [item for page in result for item in page] if pages else result


def private_repo(repo):
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo, re.ASCII):
        raise ValueError("Specify a GitHub.com repository as owner/name.")
    env = {**os.environ, "GH_PROMPT_DISABLED": "1", "GH_HOST": "github.com"}
    clean = {key: value for key, value in env.items() if key.upper() not in {"GH_TOKEN", "GITHUB_TOKEN"}}
    proc = _run(["auth", "token", "--hostname", "github.com", "--user", repo.split("/")[0]], clean)
    if not proc.returncode and proc.stdout.strip():
        env = {**clean, "GH_TOKEN": proc.stdout.strip()}
    try:
        info = api(f"repos/{repo}", env)
    except RuntimeError as exc:
        raise RuntimeError(f"Cannot access {repo}. {UPGRADE} GitHub reported: {exc}") from exc
    if info.get("private") is not True or info.get("visibility", "private") != "private":
        raise RuntimeError(f"{repo} must be private to publish evidence.")
    if not info.get("permissions", {}).get("push"):
        raise RuntimeError(f"The GitHub login for {repo} needs push access. {UPGRADE}")
    return env


@contextmanager
def locked_state(path):
    lock = path.with_suffix(path.suffix + ".lock")
    try:
        lock.mkdir()
    except FileExistsError as exc:
        raise RuntimeError(f"State is locked at {lock}. If the previous process exited, remove the empty lock and resume.") from exc
    try:
        yield
    finally:
        lock.rmdir()


def validate_media(path):
    if path.suffix.lower() not in ALLOWED or not 0 < path.stat().st_size <= MAX_BYTES:
        raise ValueError(f"{path.name}: select a nonempty image or approved short MP4 up to 5 MB.")
    if path.suffix.lower() == ".mp4":
        if path.stem.lower() == "recording":
            raise ValueError("Select a short clip instead of the full recording.")
        media = timeline(path)
        if not media["video"] or not 0 < (media["duration"] or 0) <= 120:
            raise ValueError(f"{path.name}: the approved clip must be at most two minutes.")


def draft(body_file, files):
    body = body_file.read_text(encoding="utf-8-sig").strip()
    if re.search(r"<!-- afkmode-(?:evidence|upload(?:-end)?):", body):
        raise ValueError("Use the original Markdown draft, without evidence markers.")
    paths = [file if file.is_absolute() else body_file.parent / file for file in files]
    chosen = set(path.resolve() for path in paths)
    if not 0 < len(paths) == len(chosen) <= 50:
        raise ValueError("Select 1 to 50 distinct evidence files.")
    sections = re.split(r"(?m)^## ", body)
    images = next((part for part in sections[1:] if part.startswith("Reference images\n")), "")
    refs = []
    for match in REFERENCE.finditer(images):
        target = match[2].strip("<>")
        if urlsplit(target).scheme in {"http", "https"}:
            raise ValueError("Use local paths in Reference images.")
        path = (body_file.parent / target).resolve()
        if path not in chosen or match[1].startswith("!") == (path.suffix.lower() == ".mp4"):
            raise ValueError(f"Reference {target} must match a selected image or approved MP4 link.")
        if path.suffix.lower() == ".mp4" and match[0] not in images.splitlines():
            raise ValueError(f"Place the clip reference on its own line: {target}.")
        if not match[1].lstrip("![")[:-2].strip():
            raise ValueError(f"Supply a descriptive caption for {target}.")
        validate_media(path)
        refs.append((match[2], path, match[1]))
    if chosen != {path for _, path, _ in refs} or len(refs) != len(paths):
        raise ValueError("Reference each selected file once under ## Reference images.")
    pending = re.sub(r"(?m)^## Reference images\n[\s\S]*?(?=^## |\Z)",
                     f"## Reference images\n\n{PENDING}\n\n", body).rstrip()
    return body, pending, refs


def upload(issue, repo, env, base, key, files, read_body, *, issue_refs=None):
    """Stage files in the issue, then recover URLs by stable markers even after a partial edit."""
    with TemporaryDirectory(prefix="afkmode-attach-") as directory:
        folder = Path(directory)
        lines = []
        args = []
        for index, source in files.items():
            name = f"evidence-{index}{source.suffix.lower()}"
            (folder / name).write_bytes(source.read_bytes())
            if source.suffix.lower() == ".mp4":
                caption = "![]("
            else:
                caption = issue_refs[index - 1][2] if issue_refs else f"![Evidence {index}]("
            lines.append(f"<!-- afkmode-upload:{key}:{index} -->\n\n{caption}./{name})")
            args += ["--attach", str(folder / name)]
        body_file = folder / "body.md"
        staged = "\n\n".join(lines)
        if issue_refs:
            staged += f"\n<!-- afkmode-upload-end:{key} -->"
            upload_body = base.replace(f"## Reference images\n\n{PENDING}",
                                       f"## Reference images\n\n{staged}", 1)
        else:
            upload_body = base.rstrip() + "\n\n" + staged
        body_file.write_text(upload_body, encoding="utf-8")
        error = ""
        try:
            gh(["issue", "edit", str(issue), "--repo", repo, "--body-file", str(body_file), *args], env)
        except RuntimeError as exc:
            error = str(exc)
        return uploaded(read_body(), key), error


def uploaded(body, key):
    matches = re.findall(rf"(?m)^<!-- afkmode-upload:{re.escape(key)}:(\d+) -->\r?\n(?:\r?\n)?([^\n]+)", body)
    result = {}
    for index, line in matches:
        line = line.strip()
        ref = REFERENCE.fullmatch(line)
        url = ref[2] if ref else line
        if ATTACHMENT.fullmatch(url):
            result[int(index)] = url
    return result


def rendered_attachment(html, url, *, tag="(?:a|img|video|source)"):
    """GitHub rewrites private asset links to short-lived, authenticated media URLs."""
    asset_id = url.rsplit("/", 1)[-1]
    return bool(re.search(rf'<{tag}\b[^>]*\b(?:src|href)="https://private-user-images\.githubusercontent\.com/'
                          rf'[^"<>]*{re.escape(asset_id)}[^"<>]*"', html))


def file_issue(repo, title, body_file, files, state_file, labels=(), retry_missing=False):
    body, pending, refs = draft(body_file, files)
    check_cli()
    env = private_repo(repo)
    # Key the issue to the durable state path. A changed draft cannot turn a retry into a new issue.
    key = hashlib.sha256(f"{repo.lower()}\n{state_file.resolve()}".encode()).hexdigest()[:24]
    marker = f"<!-- afkmode-evidence:{key} -->"
    base = f"{pending}\n\n{marker}"
    signature = hashlib.sha256(repr((title, body, tuple(labels),
                                    [hashlib.sha256(path.read_bytes()).hexdigest() for _, path, _ in refs])).encode()).hexdigest()
    prefix = f"repos/{repo}/issues"
    if "agent:ready" in {label.lower() for label in labels}:
        raise ValueError("Add agent:ready separately after evidence has been verified.")
    with locked_state(state_file):
        if state_file.exists():
            state = json.loads(state_file.read_text(encoding="utf-8"))
            if (state["key"], state["signature"]) != (key, signature):
                raise ValueError("Resume with the original state path, draft, media, title and labels.")
        else:
            matches = [item for item in api(prefix + "?state=all&per_page=100", env, pages=True)
                       if marker in (item.get("body") or "")]
            if matches:
                raise RuntimeError(f"An issue already has this evidence marker: {matches[0]['html_url']}. Restore the state file.")
            state = {"key": key, "signature": signature, "issue": None, "attempted": False, "urls": {}}
            write_json(state_file, state)
            args = ["issue", "create", "--repo", repo, "--title", title, "--body-file", "-"]
            for label in labels:
                args += ["--label", label]
            try:
                output = gh(args, env, base)
            except RuntimeError as exc:
                raise RuntimeError(f"Issue creation may have succeeded. Resume with {state_file} to reconcile. {exc}") from exc
            found = ISSUE_URL.search(output)
            if found:
                state["issue"] = int(found[1])
                write_json(state_file, state)
        if state["issue"] is None:
            matches = [item for item in api(prefix + "?state=all&per_page=100", env, pages=True)
                       if marker in (item.get("body") or "")]
            if len(matches) != 1:
                raise RuntimeError(f"Issue creation is unresolved (marker {marker}). Inspect GitHub before any new attempt.")
            state["issue"] = matches[0]["number"]
            write_json(state_file, state)
        issue = state["issue"]
        endpoint = f"{prefix}/{issue}"

        def read_body():
            return api(endpoint, env)["body"].replace("\r\n", "\n")

        def outside_staging(value):
            start = re.escape(f"<!-- afkmode-upload:{key}:")
            end = re.escape(f"<!-- afkmode-upload-end:{key} -->")
            return re.sub(rf"{start}.*?{end}", PENDING, value, count=1, flags=re.S).strip()

        issue_url = f"https://github.com/{repo}/issues/{issue}"
        try:
            current = read_body()
            known = {int(index): url for index, url in state["urls"].items()}
            known.update(uploaded(current, key))
            missing = {index: path for index, (_, path, _) in enumerate(refs, 1) if index not in known}
            if missing:
                if outside_staging(current) != base.strip():
                    raise RuntimeError("The remote issue body changed. Reconcile the draft and issue before retrying.")
                if state["attempted"] and not retry_missing:
                    raise RuntimeError("Inspect the issue and upload errors, then use --retry-missing for the missing files only.")
                state.update(attempted=True, urls=known)
                write_json(state_file, state)
                additions, error = upload(issue, repo, env, base, key, missing, read_body, issue_refs=refs)
                known.update(additions)
                state["urls"] = known
                write_json(state_file, state)
                if not missing.keys() <= known.keys():
                    raise RuntimeError(f"Some attachments are missing. {error or 'The returned body did not contain every attachment.'}")
            replacements = {}
            for index, (target, path, caption) in enumerate(refs, 1):
                url = known[index]
                replacements[target] = f"{caption[1:-2]}\n\n{url}\n" if path.suffix.lower() == ".mp4" else f"{caption}{url})"
            final = REFERENCE.sub(lambda m: replacements.get(m[2], m[0]), body) + f"\n\n{marker}"
            current = read_body()
            if current.strip() != final.strip():
                if outside_staging(current) != base.strip():
                    raise RuntimeError("The remote issue body changed during upload. Reconcile it before continuing.")
                api(endpoint, env, body=final)
            saved = api(endpoint, env, headers=FULL_BODY)
            if saved["body"].replace("\r\n", "\n").strip() != final.strip():
                raise RuntimeError("The saved issue body did not verify against the expected attachments.")
            for index, (_, path, _) in enumerate(refs, 1):
                if not rendered_attachment(saved.get("body_html") or "", known[index], tag="video" if path.suffix.lower() == ".mp4" else "img"):
                    raise RuntimeError(f"GitHub did not render the private attachment inline for {path.name}.")
        except RuntimeError as exc:
            raise RuntimeError(f"Issue {issue_url}, state {state_file}. Evidence files remain local. {exc}") from exc
        return {"issue": issue, "url": issue_url, "attachments": [known[index] for index in range(1, len(refs) + 1)]}

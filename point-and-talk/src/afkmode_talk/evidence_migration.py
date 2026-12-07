"""Inventory and migrate existing qa-evidence references in one private repository."""

from __future__ import annotations

import base64
import hashlib
import json
import re
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import quote, unquote

from . import evidence
from .sessions import write_json

STAGING_TITLE = "Point and Talk evidence migration"


def reference_patterns(repo):
    name = re.escape(repo)
    branch = rf"https://(?:github\.com/{name}/(?:blob|raw|tree)|raw\.githubusercontent\.com/{name})/(?:refs/heads/)?qa-evidence(?=/|[\s)\]>'\"#]|$)"
    urls = re.compile(rf"{branch}(?:/[^\s)\]>'\"`]+)?", re.IGNORECASE)
    return urls


def asset_path(url):
    path = unquote(url.split("/qa-evidence/", 1)[-1].split("?", 1)[0].split("#", 1)[0])
    return path if (path.startswith("sessions/") and Path(path).suffix.lower() in evidence.ALLOWED
                    and all(part not in {"", ".", ".."} for part in path.split("/"))) else None


def inventory(repo, checkout, env):
    urls = reference_patterns(repo)
    remote = subprocess.check_output(["git", "-C", str(checkout), "remote", "get-url", "origin"], text=True).strip()
    if not re.fullmatch(rf"(?:https://github\.com/|git@github\.com:){re.escape(repo)}(?:\.git)?", remote, re.I):
        raise ValueError("The inventory checkout must have the target repository as origin.")
    prefixes = [f"github.com/{repo}/{kind}/qa-evidence" for kind in ("blob", "raw", "tree")]
    prefixes += [f"raw.githubusercontent.com/{repo}/{ref}qa-evidence" for ref in ("", "refs/heads/")]
    grep_args = [arg for prefix in prefixes for arg in ("-e", prefix)]
    grep = subprocess.run(["git", "-C", str(checkout), "grep", "-IilF", *grep_args, "HEAD", "--"],
                          capture_output=True, text=True, encoding="utf-8")
    if grep.returncode not in (0, 1):
        raise RuntimeError(grep.stderr.strip())
    prefix = f"repos/{repo}"
    sha = evidence.api(f"{prefix}/git/ref/heads/qa-evidence", env)["object"]["sha"]
    targets = []
    for listing, detail, identifier in [
        ("issues?state=all&per_page=100", "issues", "number"),
        ("issues/comments?per_page=100", "issues/comments", "id"),
        ("pulls/comments?per_page=100", "pulls/comments", "id"),
        ("releases?per_page=100", None, "id"),
    ]:
        for item in evidence.api(f"{prefix}/{listing}", env, pages=True):
            found = sorted(set(urls.findall(item.get("body") or "")))
            if found:
                targets.append({"endpoint": f"{prefix}/{detail}/{item[identifier]}" if detail else None,
                                "url": item["html_url"], "state": item.get("state"), "references": found})
    return {"repo": repo, "sha": sha, "checkout": str(checkout.resolve()), "targets": targets,
            "tracked_references": grep.stdout.splitlines(), "urls": {}, "attempted": [], "verified": []}


def summary(plan):
    refs = {url for target in plan["targets"] for url in target["references"]}
    return {"repository": plan["repo"], "qa_evidence_sha": plan["sha"], "documents": len(plan["targets"]),
            "open": sum(target["state"] == "open" for target in plan["targets"]),
            "closed": sum(target["state"] == "closed" for target in plan["targets"]),
            "unique_assets": len({path for url in refs if (path := asset_path(url))}),
            "manual_references": [target["url"] for target in plan["targets"] if
                                  not target["endpoint"] or any(not asset_path(url) for url in target["references"])],
            "tracked_references": plan["tracked_references"], "verified": len(plan["verified"])}


def migrate(repo, checkout, state_file, staging_issue=None, retry_missing=False):
    env = evidence.private_repo(repo)
    with evidence.locked_state(state_file):
        if staging_issue is None:
            if state_file.exists():
                raise ValueError("Choose a new state file for a fresh dry run. Keep the original for resuming.")
            plan = inventory(repo, checkout, env)
            write_json(state_file, plan)
            return summary(plan)
        evidence.check_cli()
        plan = json.loads(state_file.read_text(encoding="utf-8"))
        if plan["repo"].lower() != repo.lower() or plan.get("staging_issue", staging_issue) != staging_issue:
            raise ValueError("Resume with the repository and staging issue recorded in the migration state.")
        if not plan["targets"]:
            return summary(plan)
        prefix = f"repos/{repo}"
        stage = f"{prefix}/issues/{staging_issue}"
        issue = evidence.api(stage, env)
        if issue["title"] != STAGING_TITLE or "pull_request" in issue:
            raise ValueError(f"Choose a dedicated private issue titled '{STAGING_TITLE}'.")
        key = hashlib.sha256(f"{repo.lower()}:{plan['sha']}".encode()).hexdigest()[:24]
        marker = f"<!-- afkmode-migration:{key} -->"
        current = (issue.get("body") or "").strip()
        if current and marker not in current:
            raise ValueError("Use an empty staging issue or the issue already marked for this migration.")
        if evidence.api(f"{prefix}/git/ref/heads/qa-evidence", env)["object"]["sha"] != plan["sha"]:
            raise RuntimeError("The evidence branch changed after inventory. Resolve the difference before applying this plan.")
        plan["staging_issue"] = staging_issue
        paths = sorted({path for target in plan["targets"] if target["endpoint"]
                        for url in target["references"] if (path := asset_path(url))})
        indexed = dict(enumerate(paths, 1))
        known = plan["urls"]

        def read_stage():
            return (evidence.api(stage, env).get("body") or "").replace("\r\n", "\n")

        known = {int(index): url for index, url in known.items()}
        known.update(evidence.uploaded(read_stage(), key))
        plan["urls"] = known
        write_json(state_file, plan)
        missing = [index for index in indexed if index not in known]
        staging_base = marker + "\n\nAttachments staged for migration. Keep this issue for the migration audit."
        for offset in range(0, len(missing), 50):
            batch = missing[offset:offset + 50]
            if set(batch).intersection(plan["attempted"]) and not retry_missing:
                raise RuntimeError("Inspect the staging issue and upload errors before using --retry-missing.")
            with TemporaryDirectory(prefix="afkmode-migrate-") as directory:
                files = {}
                for index in batch:
                    path = indexed[index]
                    src = evidence.api(f"{prefix}/contents/{quote(path)}?ref={plan['sha']}", env)
                    if src.get("encoding") != "base64" or not 0 < src["size"] <= evidence.MAX_BYTES:
                        raise RuntimeError(f"Cannot migrate {path} as an attachment. The branch remains available.")
                    file = Path(directory) / f"{index}{Path(path).suffix}"
                    data = base64.b64decode(src["content"])
                    if len(data) != src["size"]:
                        raise RuntimeError(f"Downloaded size mismatch for {path}.")
                    file.write_bytes(data)
                    evidence.validate_media(file)
                    files[index] = file
                plan["attempted"].extend(index for index in batch if index not in plan["attempted"])
                write_json(state_file, plan)
                retained = []
                for index, url in sorted(known.items()):
                    link = url if Path(indexed[index]).suffix.lower() == ".mp4" else f"![Evidence {index}]({url})"
                    retained.append(f"<!-- afkmode-upload:{key}:{index} -->\n\n{link}")
                base = "\n\n".join([staging_base, *retained])
                additions, error = evidence.upload(staging_issue, repo, env, base, key, files, read_stage)
                known.update(additions)
                write_json(state_file, plan)
                if not files.keys() <= known.keys():
                    raise RuntimeError(f"Attachment upload incomplete for staging issue #{staging_issue}. {error}")
        if known:
            staged = evidence.api(stage, env, headers=evidence.FULL_BODY)
            for index, path in indexed.items():
                if not evidence.rendered_attachment(staged.get("body_html") or "", known[index],
                                                    tag="video" if Path(path).suffix.lower() == ".mp4" else "img"):
                    raise RuntimeError(f"Private attachment for {path} did not render in staging issue #{staging_issue}.")
        by_path = {path: known[index] for index, path in indexed.items()}
        plan["mapping"] = {url: by_path[path] for target in plan["targets"] for url in target["references"]
                           if (path := asset_path(url)) in by_path}
        write_json(state_file, plan)
        urls = reference_patterns(repo)
        failures = []
        for target in plan["targets"]:
            endpoint = target["endpoint"]
            if not endpoint or endpoint in plan["verified"]:
                continue
            mapping = {old: plan["mapping"][old] for old in target["references"] if old in plan["mapping"]}
            if not mapping:
                continue
            try:
                original = evidence.api(endpoint, env)["body"] or ""
                expected = urls.sub(lambda match: mapping.get(match[0], match[0]), original)
                if not all(new in expected for new in mapping.values()):
                    raise RuntimeError("Original reference changed since inventory.")
                if expected != original:
                    evidence.api(endpoint, env, body=expected)
                item = evidence.api(endpoint, env, headers=evidence.FULL_BODY)
                rendered = item.get("body_html") or ""
                images = {ref[2] for ref in evidence.REFERENCE.finditer(expected) if ref[1].startswith("!")}
                for url in mapping.values():
                    if url in images:
                        visible = evidence.rendered_attachment(rendered, url, tag="img")
                    else:
                        # GitHub leaves a clickable attachment URL on ordinary Markdown links.
                        link = re.search(rf'<a\b[^>]*\bhref="{re.escape(url)}"', rendered)
                        visible = link or evidence.rendered_attachment(rendered, url, tag="(?:a|video)")
                    if not visible:
                        raise RuntimeError("A migrated attachment did not render in the saved body.")
                if item["body"] != expected:
                    raise RuntimeError("The rewritten body could not be verified.")
                plan["verified"].append(endpoint)
                write_json(state_file, plan)
            except RuntimeError as exc:
                failures.append(f"{target['url']}: {exc}")
        if failures:
            raise RuntimeError("Migration incomplete. Resume from the existing state file.\n" + "\n".join(failures))
        return summary(plan)

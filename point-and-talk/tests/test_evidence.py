"""Exercise filing and migration through a mocked GitHub CLI."""

import base64
import json
import re
from pathlib import Path
from subprocess import CompletedProcess

import pytest

from afkmode_talk import evidence, evidence_migration

REPO = "owner/project"
PREFIX = f"repos/{REPO}"
BRANCH = f"https://github.com/{REPO}/blob/qa-evidence/sessions/run/"


class GitHub:
    def __init__(self, monkeypatch):
        monkeypatch.setattr(evidence, "_run", self.run)
        monkeypatch.setenv("GH_TOKEN", "ambient")
        self.version = "2.106.1"
        self.attach_flag = True
        self.repo = {"private": True, "permissions": {"push": True}}
        self.issues = {}
        self.attachments = []
        self.creates = 0
        self.lost_creation_response = False
        self.fail_upload = set()
        self.comments = []
        self.downloads = []
        self.patches = []

    def run(self, args, env=None, payload=None):
        def ok(value):
            return CompletedProcess(args, 0, value if isinstance(value, str) else json.dumps(value), "")

        def fail(message):
            return CompletedProcess(args, 1, "", message)

        if args == ["--version"]:
            return ok(f"gh version {self.version} (2026-12-04)\n")
        if args == ["issue", "edit", "--help"]:
            return ok("    --attach file  Attach an image" if self.attach_flag else "Usage: gh issue edit")
        if args[:2] == ["auth", "token"]:
            assert args[-1] == "owner" and "GH_TOKEN" not in env
            return ok("owner-token\n")
        assert env["GH_TOKEN"] == "owner-token"
        if args[:2] == ["issue", "create"]:
            number = 17
            self.creates += 1
            assert "/blob/" not in payload and "a b.jpg" not in payload
            self.issues[number] = {"body": payload, "number": number, "state": "open",
                                   "html_url": f"https://github.com/{REPO}/issues/{number}"}
            return fail("connection lost") if self.lost_creation_response else ok(self.issues[number]["html_url"])
        if args[:2] == ["issue", "edit"]:
            issue = self.issues[int(args[2])]
            body = Path(args[args.index("--body-file") + 1]).read_text(encoding="utf-8")
            files = [Path(args[index + 1]).name for index, arg in enumerate(args) if arg == "--attach"]
            for file in files:
                if file not in self.fail_upload:
                    self.attachments.append(file)
                    asset = f"https://github.com/user-attachments/assets/{len(self.attachments):08x}-face"
                    if file.endswith(".mp4"):
                        body = body.replace(f"![](./{file})", asset)
                    else:
                        body = body.replace(f"./{file})", f"{asset})")
            issue["body"] = body
            return fail("HTTP 403: upload denied") if self.fail_upload.intersection(files) else ok("")
        assert args[:2] == ["api", "--method"], args
        method, endpoint = args[2:4]
        assert method in {"GET", "PATCH"} and "lfs" not in endpoint
        if endpoint == PREFIX:
            return ok(self.repo) if self.repo else fail("HTTP 401")
        if endpoint.startswith(PREFIX + "/issues?"):
            assert method == "GET" and "state=all" in endpoint
            return ok([list(self.issues.values())])
        if endpoint.startswith(PREFIX + "/issues/comments?"):
            return ok([self.comments])
        if endpoint.startswith((PREFIX + "/pulls/comments?", PREFIX + "/releases?")):
            return ok([[]])
        if endpoint == PREFIX + "/git/ref/heads/qa-evidence":
            assert method == "GET"
            return ok({"object": {"sha": "source-sha"}})
        if endpoint.startswith(PREFIX + "/contents/"):
            assert method == "GET" and endpoint.endswith("?ref=source-sha")
            self.downloads.append(endpoint)
            return ok({"encoding": "base64", "size": 3, "content": base64.b64encode(b"jpg").decode()})
        if re.fullmatch(rf"{PREFIX}/issues/(?:comments/)?\d+", endpoint):
            number = int(endpoint.rsplit("/", 1)[-1])
            item = next(comment for comment in self.comments if comment["id"] == number) if "/comments/" in endpoint else self.issues[number]
            if method == "PATCH":
                self.patches.append(endpoint)
                assert list(json.loads(payload)) == ["body"]
                item.update(json.loads(payload))
            rendered = []
            for url in evidence.ATTACHMENT.findall(item["body"]):
                asset_id = url.rsplit("/", 1)[-1]
                is_clip = self.attachments[int(asset_id.split("-")[0], 16) - 1].endswith(".mp4")
                if is_clip:
                    rendered.append(f'<video src="https://private-user-images.githubusercontent.com/123/{asset_id}">')
                elif any(ref[2] == url and ref[1].startswith("!") for ref in evidence.REFERENCE.finditer(item["body"])):
                    rendered.append(f'<img src="https://private-user-images.githubusercontent.com/123/{asset_id}">')
                else:
                    rendered.append(f'<a href="{url}">')
            return ok({**item, "body_html": "".join(rendered)})
        pytest.fail(f"Unexpected GitHub command: {args}")


@pytest.fixture
def github(monkeypatch):
    return GitHub(monkeypatch)


@pytest.fixture
def file_issue(tmp_path):
    body = tmp_path / "body.md"
    body.write_text("## Summary\n\nThe problem.\n\n## Reference images\n\n"
                    "![00:02 First caption](./a b.jpg)\n\n![00:05 Second caption](./b.png)\n\n"
                    "## Result\n\nKeep this text.\n", encoding="utf-8")
    (tmp_path / "a b.jpg").write_bytes(b"abc")
    (tmp_path / "b.png").write_bytes(b"png")

    def file(**kwargs):
        return evidence.file_issue(REPO, "Fix the problem", body, [Path("b.png"), Path("a b.jpg")],
                                   tmp_path / "issue.json", **kwargs)

    return file


def test_file_and_resume_preserve_order_captions_and_body(github, file_issue):
    result = file_issue()
    assert result["url"] == f"https://github.com/{REPO}/issues/17"
    assert file_issue() == result
    assert github.creates == 1 and github.attachments == ["evidence-1.jpg", "evidence-2.png"]
    saved = github.issues[17]["body"]
    first, second = result["attachments"]
    assert f"![00:02 First caption]({first})\n\n![00:05 Second caption]({second})" in saved
    assert "## Result\n\nKeep this text." in saved and "./" not in saved


@pytest.mark.parametrize("attribute,value,message", [
    ("version", "2.95.0", "Install the latest"),
    ("attach_flag", False, "Install the latest"),
    ("repo", None, "gh auth login"),
    ("repo", {"private": False}, "must be private"),
    ("repo", {"private": True, "permissions": {"push": False}}, "push access"),
])
def test_preflight_failure_does_not_create(github, file_issue, attribute, value, message):
    setattr(github, attribute, value)
    with pytest.raises(RuntimeError, match=message):
        file_issue()
    assert github.creates == 0 and not github.attachments


def test_ambiguous_creation_and_partial_upload_resume(github, file_issue):
    github.lost_creation_response = True
    github.fail_upload = {"evidence-2.png"}
    with pytest.raises(RuntimeError, match="creation may have succeeded"):
        file_issue()
    with pytest.raises(RuntimeError, match=r"issues/17.*upload denied"):
        file_issue()
    with pytest.raises(RuntimeError, match="Inspect the issue"):
        file_issue()
    assert github.attachments == ["evidence-1.jpg"]
    github.fail_upload.clear()
    assert file_issue(retry_missing=True)["issue"] == 17
    assert github.creates == 1 and github.attachments == ["evidence-1.jpg", "evidence-2.png"]


def test_approved_clip_keeps_caption_and_uses_a_player(github, monkeypatch, tmp_path):
    source = tmp_path / "short.mp4"
    source.write_bytes(b"mp4")
    body = tmp_path / "draft.md"
    body.write_text("## Reference images\n\n[00:07 Clip caption](./short.mp4)", encoding="utf-8")
    duration = 121
    monkeypatch.setattr(evidence, "timeline", lambda path: {"video": [{}], "duration": duration})
    with pytest.raises(ValueError, match="at most two minutes"):
        evidence.file_issue(REPO, "Fix", body, [source], tmp_path / "issue.json")
    assert github.creates == 0
    duration = 1
    result = evidence.file_issue(REPO, "Fix", body, [source], tmp_path / "issue.json")
    assert f"00:07 Clip caption\n\n{result['attachments'][0]}\n" in github.issues[17]["body"]


def test_migration_keeps_originals_until_uploads_succeed(github, monkeypatch, tmp_path):
    one, two = BRANCH + "a.jpg?raw=true", BRANCH + "b.png?raw=true"
    github.issues = {
        17: {"number": 17, "body": f"![Open caption]({one})", "state": "open", "html_url": "issue17"},
        18: {"number": 18, "body": f"![Closed caption]({two})", "state": "closed", "html_url": "issue18"},
        19: {"number": 19, "body": "", "title": evidence_migration.STAGING_TITLE, "html_url": "issue19"},
    }
    github.comments = [{"id": 42, "body": f"[Comment caption]({one})", "html_url": "comment42"}]
    monkeypatch.setattr(evidence_migration.subprocess, "check_output", lambda *a, **kw: f"https://github.com/{REPO}.git")
    monkeypatch.setattr(evidence_migration.subprocess, "run",
                        lambda *a, **kw: CompletedProcess(a, 0, "HEAD:docs/report.md\n", ""))
    state = tmp_path / "migration.json"
    result = evidence_migration.migrate(REPO, tmp_path, state)
    assert result["documents"] == 3 and result["unique_assets"] == 2 and result["tracked_references"]
    assert not github.downloads and not github.patches and not github.attachments
    github.fail_upload = {"evidence-2.png"}
    with pytest.raises(RuntimeError, match="upload incomplete"):
        evidence_migration.migrate(REPO, tmp_path, state, 19)
    assert not github.patches and github.issues[17]["body"] == f"![Open caption]({one})"
    assert github.issues[18]["body"] == f"![Closed caption]({two})"
    github.fail_upload.clear()
    result = evidence_migration.migrate(REPO, tmp_path, state, 19, retry_missing=True)
    assert result["verified"] == 3 and github.issues[18]["state"] == "closed"
    mapping = json.loads(state.read_text(encoding="utf-8"))["mapping"]
    assert github.comments[0]["body"] == f"[Comment caption]({mapping[one]})"
    assert github.attachments == ["evidence-1.jpg", "evidence-2.png"] and len(github.downloads) == 3

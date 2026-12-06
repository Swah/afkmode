import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import privacy_scan as ps  # noqa: E402

# Bad fixtures are assembled at runtime so this file scans clean.
GH = "gh" + "p_" + "A" * 36
AWS = "AK" + "IA" + "B" * 16
KEY = "-----BEGIN " + "RSA PRIVATE" + " KEY-----"
SLACK = "xo" + "xb-" + "1234567890-abcdefghij"
OPENAI = "s" + "k-" + "a" * 24
ANTH = "s" + "k-" + "ant-" + "a" * 24
GOOG = "AI" + "za" + "A" * 35
WINPATH = "C" + ":\\" + "Users" + "\\" + "bobsmith" + "\\proj"
WINPATH2 = "D" + ":/" + "Users" + "/" + "bobsmith"
LINPATH = "/" + "home" + "/" + "bobsmith" + "/code"
MACPATH = "/" + "Users" + "/" + "bobsmith" + "/code"
EMAIL = "bob" + "@" + "corp.test"


def kinds(text, denylist=()):
    return [f.kind for f in ps.scan_text("x", text, ps.compile_denylist(denylist))]


class TextChecks(unittest.TestCase):
    def test_secrets(self):
        for s, k in [(GH, "github-token"), (AWS, "aws-access-key"), (KEY, "private-key"),
                     (SLACK, "slack-token"), (OPENAI, "openai-key"), (ANTH, "anthropic-key"),
                     (GOOG, "google-api-key"), ("github_pat_" + "A" * 30, "github-token")]:
            self.assertIn("secret:" + k, kinds("token = " + s), k)

    def test_redaction_never_echoes_full_secret(self):
        f = ps.scan_text("x", GH)[0]
        self.assertNotEqual(f.match, GH)
        self.assertIn("***", f.match)

    def test_paths(self):
        for p in (WINPATH, WINPATH2, LINPATH, MACPATH):
            self.assertIn("personal-path", kinds("see " + p), p)

    def test_path_placeholders_ok(self):
        for p in ("C" + ":\\Users\\you\\x", "/home/example/x", "C" + ":\\Users\\USERNAME\\x",
                  "%USERPROFILE%\\x", "C" + ":\\Users\\<user>\\x"):
            self.assertEqual(kinds(p), [], p)

    def test_emails(self):
        self.assertIn("email", kinds("contact " + EMAIL))
        for ok in ("12345+bob@users.noreply.github.com", "noreply@anthropic.com",
                   "a@example.com", "a@mail.example.org", "a@host.invalid"):
            self.assertEqual(kinds(ok), [], ok)
        self.assertEqual(kinds("uses: actions/checkout@v4"), [])

    def test_denylist(self):
        self.assertIn("denylist", kinds("My Secret Game rocks", ["secret game"]))
        self.assertEqual(kinds("Secretgames", ["secret game"]), [])
        self.assertEqual(kinds("supersecret", ["secret"]), [])

    def test_allow_marker(self):
        self.assertEqual(kinds(GH + "  # privacy-scan: allow"), [])

    def test_binary_skipped(self):
        self.assertEqual(ps.scan_bytes("b", b"\0" + GH.encode()), [])


class Cli(unittest.TestCase):
    def run_main(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                code = ps.main(list(argv))
            except SystemExit as e:
                code = e.code
        return code, out.getvalue(), err.getvalue()

    def test_usage_error(self):
        self.assertEqual(self.run_main()[0], 2)

    def test_paths_and_exit_codes(self):
        with tempfile.TemporaryDirectory() as d:
            clean = Path(d, "clean.txt")
            clean.write_text("hello\n")
            bad = Path(d, "bad.txt")
            bad.write_text("a\n" + GH + "\n")
            self.assertEqual(self.run_main(str(clean))[0], 0)
            code, out, _ = self.run_main(str(bad))
            self.assertEqual(code, 1)
            self.assertIn("bad.txt:2: secret:github-token", out)
            self.assertNotIn(GH, out)
            self.assertEqual(self.run_main(str(Path(d, "missing")))[0], 2)

    def test_denylist_file(self):
        with tempfile.TemporaryDirectory() as d:
            dl = Path(d, "dl.txt")
            dl.write_text("# comment\nforbidden\n")
            f = Path(d, "f.txt")
            f.write_text("a Forbidden word\n")
            self.assertEqual(self.run_main("--denylist", str(dl), str(f))[0], 1)
            self.assertEqual(self.run_main("--denylist", str(Path(d, "nope")), str(f))[0], 2)

    def test_profile_denylist(self):
        with tempfile.TemporaryDirectory() as d:
            prof = Path(d, "profile.yml")
            prof.write_text("privacy:\n  denylist:\n    - forbidden\n    - 'other thing'\nprojects: {}\n")
            f = Path(d, "f.txt")
            f.write_text("an other thing here\n")
            old = os.environ.get("AFKMODE_PROFILE")
            try:
                os.environ["AFKMODE_PROFILE"] = str(prof)
                self.assertEqual(self.run_main("--profile-denylist", str(f))[0], 1)
                os.environ["AFKMODE_PROFILE"] = str(Path(d, "none.yml"))
                code, out, _ = self.run_main("--profile-denylist", str(f))
                self.assertEqual(code, 0)
                self.assertIn("note:", out)
            finally:
                if old is None:
                    os.environ.pop("AFKMODE_PROFILE", None)
                else:
                    os.environ["AFKMODE_PROFILE"] = old

    def test_simple_yaml_parser(self):
        txt = "a: 1\nprivacy:\n  denylist:\n    - one\n    - \"two words\"  # c\n  other: x\nz:\n  - nope\n"
        self.assertEqual(ps._simple_denylist(txt), ["one", "two words"])


def run_git(cwd, *args, env=None):
    e = dict(os.environ)
    e.update(env or {})
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, env=e)


class GitModes(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        run_git(self.root, "init", "-q")
        run_git(self.root, "config", "user.name", "tester")
        run_git(self.root, "config", "user.email", "1+tester@users.noreply.github.com")
        run_git(self.root, "config", "commit.gpgsign", "false")
        self.cwd = os.getcwd()
        os.chdir(self.root)

    def tearDown(self):
        os.chdir(self.cwd)
        self.tmp.cleanup()

    def main(self, *argv):
        return Cli.run_main(self, *argv)

    def test_all_and_staged(self):
        Path(self.root, "ok.txt").write_text("fine\n")
        Path(self.root, "bad.txt").write_text(GH + "\n")
        run_git(self.root, "add", "ok.txt")
        self.assertEqual(self.main("--staged")[0], 0)
        run_git(self.root, "add", "bad.txt")
        code, out, _ = self.main("--staged")
        self.assertEqual(code, 1)
        self.assertIn("bad.txt:1:", out)
        # staged content is what counts: fix the working tree but leave the index bad
        Path(self.root, "bad.txt").write_text("fixed\n")
        self.assertEqual(self.main("--staged")[0], 1)
        self.assertEqual(self.main("--all")[0], 0)  # --all scans tracked files from the work tree
        run_git(self.root, "add", "bad.txt")
        self.assertEqual(self.main("--staged")[0], 0)
        self.assertEqual(self.main("--all")[0], 0)

    def commit(self, msg, email=None):
        Path(self.root, "f.txt").write_text(msg + "\n", encoding="utf-8")
        run_git(self.root, "add", "f.txt")
        env = {}
        if email:
            env = {"GIT_AUTHOR_EMAIL": email, "GIT_COMMITTER_EMAIL": email}
        run_git(self.root, "commit", "-q", "-m", msg, env=env)

    def test_commits(self):
        self.commit("base")
        run_git(self.root, "tag", "base")
        self.commit("good change\n\nCo-Authored-By: Claude <noreply@anthropic.com>")
        self.assertEqual(self.main("--commits", "base..HEAD")[0], 0)
        self.commit("bad email", email=EMAIL)
        code, out, _ = self.main("--commits", "base..HEAD")
        self.assertEqual(code, 1)
        self.assertIn("commit-author-email", out)
        self.assertNotIn(EMAIL, out)

    def test_commit_message_checks(self):
        self.commit("base")
        run_git(self.root, "tag", "base")
        self.commit("fix " + WINPATH)
        self.assertIn("personal-path", self.main("--commits", "base..HEAD")[1])
        dl = Path(self.root, "..", "dl-%d.txt" % os.getpid())
        dl.write_text("zebra\n")
        try:
            self.commit("about a zebra")
            self.assertIn("denylist", self.main("--denylist", str(dl), "--commits", "HEAD~1..HEAD")[1])
        finally:
            dl.unlink()

    def test_bad_range(self):
        self.commit("base")
        self.assertEqual(self.main("--commits", "nope..HEAD")[0], 2)


if __name__ == "__main__":
    unittest.main()

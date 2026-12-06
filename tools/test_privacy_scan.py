import contextlib
import io
import os
import shutil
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
BS = chr(92)
HERE = os.path.dirname(os.path.abspath(__file__))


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


class PathHardening(unittest.TestCase):
    def test_case_insensitive_windows(self):
        for p in ("c" + ":" + BS + "users" + BS + "bob", "C" + ":" + BS + "USERS" + BS + "bob",
                  "d" + ":/uSeRs/bob"):
            self.assertIn("personal-path", kinds(p), p)

    def test_gitbash_wsl_and_eol(self):
        for p in ("/c/" + "Users/bob/x", "/mnt/c/" + "Users/bob/x", "/mnt/D/" + "users/bob",
                  "cd /home" + "/bob", "'/Users" + "/bob'", "/home" + "/bob"):
            self.assertIn("personal-path", kinds(p), p)
        self.assertEqual(kinds("/c/Users/you/x"), [])
        self.assertEqual(kinds("see https://example.com/home/foo/bar"), [])

    def test_any_drive_path(self):
        self.assertIn("absolute-path", kinds("E" + ":" + BS + "Games" + BS + "stuff"))
        self.assertIn("absolute-path", kinds("open F" + ":/work" + "stuff/x"))
        for ok in ("C" + ":" + BS + "Windows" + BS + "System32", "C" + ":" + BS + "path" + BS + "to" + BS + "x",
                   "X" + ":" + BS + "example", "%APPDATA%" + BS + "thing", "C" + ":" + BS + "Program Files" + BS + "x",
                   "re.compile(r'[a-z]:" + BS + BS + "d+')", "key: " + BS + "d", "a:" + BS + "d",
                   "https://example.com/a", "Z" + ":" + BS + "e"):
            self.assertEqual(kinds(ok), [], ok)

    def test_unc(self):
        self.assertIn("unc-path", kinds(BS * 2 + "fileserver" + BS + "docs" + BS + "a"))
        self.assertEqual(kinds(BS * 2 + "server" + BS + "share"), [])
        self.assertEqual(kinds(BS * 2 + "?" + BS + "pipe"), [])

    def test_redaction_heavy(self):
        f = ps.scan_text("x", "mail " + EMAIL)[0]
        self.assertEqual(f.match, "b***[len=%d]" % len(EMAIL))
        f = ps.scan_text("x", "a Zebra here", ps.compile_denylist(["zebra"]))[0]
        self.assertEqual(f.match, "Z***[len=5]")

    def test_utf16_decoded_and_binary_counted(self):
        self.assertIn("secret:github-token", [f.kind for f in ps.scan_bytes("u", ("x " + GH).encode("utf-16"))])
        self.assertIn("secret:github-token", [f.kind for f in ps.scan_bytes("u", b"\xef\xbb\xbf" + GH.encode())])
        stats = {}
        self.assertEqual(ps.scan_bytes("b", b"\0\1\2", (), stats), [])
        self.assertEqual(stats["binary"], 1)

    def test_filename_scan(self):
        dl = ps.compile_denylist(["zebra"])
        fs = ps.scan_name("docs/zebra notes.md", dl)
        self.assertEqual([f.kind for f in fs], ["denylist"])
        self.assertNotIn("zebra", fs[0].path)
        self.assertEqual(ps.scan_name("docs/ok.md", dl), [])
        self.assertIn("personal-path", [f.kind for f in ps.scan_name("/home" + "/bob/x.txt")])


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

    def test_names_in_commits(self):
        self.commit("base")
        run_git(self.root, "tag", "base")
        run_git(self.root, "config", "user.name", "Zed Zebra")
        self.commit("change one")
        dl = Path(self.root, "..", "dl2-%d.txt" % os.getpid())
        dl.write_text("zebra\n")
        try:
            code, out, _ = self.main("--denylist", str(dl), "--commits", "base..HEAD")
            self.assertEqual(code, 1)
            self.assertIn("commit-author-name-denylist", out)
            self.assertNotIn("Zebra", out)
        finally:
            dl.unlink()
        code, out, _ = self.main("--require-login", "someone,else", "--commits", "base..HEAD")
        self.assertIn("commit-author-name", out)
        self.assertEqual(self.main("--require-login", "zed zebra", "--commits", "base..HEAD")[0], 0)

    def test_require_login_allows_bots_claude_github(self):
        self.commit("base")
        run_git(self.root, "tag", "base")
        for nm, em in (("github-actions[bot]", "41898282+github-actions[bot]@users.noreply.github.com"),
                       ("Claude", "noreply@anthropic.com"), ("GitHub", "noreply@github.com")):
            Path(self.root, "f.txt").write_text(nm + "\n")
            run_git(self.root, "add", "f.txt")
            run_git(self.root, "commit", "-q", "-m", "c " + nm,
                    env={"GIT_AUTHOR_NAME": nm, "GIT_AUTHOR_EMAIL": em, "GIT_COMMITTER_NAME": "GitHub",
                         "GIT_COMMITTER_EMAIL": "noreply@github.com"})
        self.assertEqual(self.main("--require-login", "tester", "--commits", "base..HEAD")[0], 0)

    def test_annotated_tag_tagger(self):
        self.commit("base")
        run_git(self.root, "tag", "base")
        self.commit("next")
        run_git(self.root, "tag", "-a", "v1", "-m", "release " + WINPATH,
                env={"GIT_COMMITTER_EMAIL": EMAIL})
        code, out, _ = self.main("--commits", "base..HEAD")
        self.assertEqual(code, 1)
        self.assertIn("commit-tagger-email", out)
        self.assertIn("tag:", out)

    def test_new_branch_range(self):
        self.commit("base")
        code, out, _ = self.main("--commits", "HEAD --not --remotes")
        self.assertEqual(code, 0)
        self.assertEqual(self.main("--commits", "HEAD --output=x")[0], 2)

    def test_filenames_in_all_and_staged(self):
        Path(self.root, "zebra-plans.txt").write_text("fine\n")
        run_git(self.root, "add", "zebra-plans.txt")
        dl = Path(self.root, "..", "dl3-%d.txt" % os.getpid())
        dl.write_text("zebra\n")
        try:
            for mode in ("--staged", "--all"):
                code, out, _ = self.main("--denylist", str(dl), mode)
                self.assertEqual(code, 1, mode)
                self.assertNotIn("zebra", out)
        finally:
            dl.unlink()

    def test_message_file(self):
        m = Path(self.root, "msg.txt")
        # -m style message: '#' lines are real content and are scanned
        m.write_text("# heading " + WINPATH + "\n")
        self.assertEqual(self.main("--message-file", str(m))[0], 1)
        # editor template: comment lines dropped, scissors cut
        m.write_text("fine subject\n# Please enter the commit message for your changes.\n# " + WINPATH + "\n")
        self.assertEqual(self.main("--message-file", str(m))[0], 0)
        m.write_text("fine subject\n# ------------------------ >8 ------------------------\ndiff " + WINPATH + "\n")
        self.assertEqual(self.main("--message-file", str(m))[0], 0)
        m.write_text("subject " + WINPATH + "\n")
        code, out, _ = self.main("--message-file", str(m))
        self.assertEqual(code, 1)
        self.assertIn("personal-path", out)
        self.assertEqual(self.main("--message-file", str(Path(self.root, "nope")))[0], 2)

    def test_message_file_custom_comment_char(self):
        run_git(self.root, "config", "core.commentChar", ";")
        m = Path(self.root, "msg.txt")
        m.write_text("fine subject\n; Please enter the commit message for your changes.\n; " + WINPATH + "\n")
        self.assertEqual(self.main("--message-file", str(m))[0], 0)
        m.write_text("fine subject\n# Please enter the commit message for your changes.\n# " + WINPATH + "\n")
        self.assertEqual(self.main("--message-file", str(m))[0], 1)

    def test_flagged_filename_never_printed(self):
        d = Path(self.root, "zebra-dir")
        d.mkdir()
        f = d / "n.txt"
        f.write_text(GH + "\n")
        dl = Path(self.root, "dl4.txt")
        dl.write_text("zebra\n")
        run_git(self.root, "add", "zebra-dir/n.txt")
        for argv in (("--all",), ("--staged",), (str(d),)):
            code, out, err = self.main("--denylist", str(dl), *argv)
            self.assertEqual(code, 1, argv)
            self.assertNotIn("zebra", out + err, argv)
            self.assertIn("<filename:", out)
            self.assertIn("secret:github-token", out)

    def test_errors_are_generic(self):
        code, out, err = self.main("--commits", "nope-zebra..HEAD")
        self.assertEqual(code, 2)
        self.assertNotIn("zebra", out + err)
        code, out, err = self.main(str(Path(self.root, "missing-zebra")))
        self.assertEqual(code, 2)
        self.assertNotIn("zebra", out + err)

    def test_binary_count_in_summary(self):
        Path(self.root, "b.bin").write_bytes(b"\0\1\2")
        run_git(self.root, "add", "b.bin")
        code, out, _ = self.main("--all")
        self.assertEqual(code, 0)
        self.assertIn("1 binary file(s) skipped", out)


def sh_available():
    return subprocess.run(["git", "--exec-path"], capture_output=True).returncode == 0


class Hooks(unittest.TestCase):
    """Simulate the real hooks in throwaway repos (hooksPath points at this repo's tools/hooks)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.remote = base / "remote.git"
        self.work = base / "work"
        subprocess.run(["git", "init", "-q", "--bare", str(self.remote)], check=True)
        self.work.mkdir()
        # The hooks run <repo>/tools/privacy_scan.py, so give the temp repo a copy of the tools.
        tools = self.work / "tools"
        (tools / "hooks").mkdir(parents=True)
        shutil.copy(os.path.join(HERE, "privacy_scan.py"), tools / "privacy_scan.py")
        for h in ("pre-commit", "commit-msg", "pre-push"):
            data = Path(HERE, "hooks", h).read_bytes()
            self.assertNotIn(b"\r", data, h + " must be LF")
            (tools / "hooks" / h).write_bytes(data)
            os.chmod(tools / "hooks" / h, 0o755)
        for a in (["init", "-q"], ["config", "user.name", "tester"],
                  ["config", "user.email", "1+tester@users.noreply.github.com"],
                  ["config", "commit.gpgsign", "false"], ["config", "core.hooksPath", "tools/hooks"],
                  ["remote", "add", "origin", str(self.remote)]):
            run_git(str(self.work), *a)
        self.env = dict(os.environ, AFKMODE_PROFILE=str(base / "profile.yml"))
        (base / "profile.yml").write_text("privacy:\n  denylist:\n    - zebra\n")

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.work, capture_output=True, text=True, env=self.env)

    def commit(self, msg, content="x"):
        Path(self.work, "f.txt").write_text(content + "\n")
        self.git("add", "f.txt")
        return self.git("commit", "-q", "-m", msg)

    def test_commit_msg_hook(self):
        r = self.commit("about a zebra")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("denylist", r.stdout + r.stderr)
        self.assertEqual(self.commit("fine message").returncode, 0)

    def test_pre_push_hook(self):
        self.assertEqual(self.commit("first").returncode, 0)
        r = self.git("push", "origin", "HEAD:refs/heads/main")
        self.assertEqual(r.returncode, 0, r.stderr)
        # a bad commit that slipped past commit-msg (hook bypass)
        Path(self.work, "f.txt").write_text("y\n")
        self.git("add", "f.txt")
        self.git("commit", "-q", "--no-verify", "-m", "zebra work")
        r = self.git("push", "origin", "HEAD:refs/heads/main")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("denylist", r.stdout + r.stderr)
        # new branch containing the bad commit is checked via --not --remotes
        r = self.git("push", "origin", "HEAD:refs/heads/other")
        self.assertNotEqual(r.returncode, 0)
        # deleting a remote ref is fine
        self.assertEqual(self.git("push", "origin", ":refs/heads/main").returncode, 0)

    def test_pre_push_author_name_check(self):
        self.assertEqual(self.commit("first").returncode, 0)
        # no login configured: skipped with a note
        r = self.git("push", "origin", "HEAD:refs/heads/a")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("skipping the author name check", r.stderr)
        # configured login that does not match the commit author name
        self.git("config", "afkmode.login", "someone-else")
        self.assertEqual(self.commit("second", "z").returncode, 0)
        r = self.git("push", "origin", "HEAD:refs/heads/b")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("commit-author-name", r.stdout + r.stderr)
        # matching login, via github.user fallback
        self.git("config", "--unset", "afkmode.login")
        self.git("config", "github.user", "tester")
        self.assertEqual(self.git("push", "origin", "HEAD:refs/heads/main").returncode, 0)

    def test_install_hooks_login(self):
        shutil.copy(os.path.join(HERE, "install_hooks.py"), self.work / "tools" / "install_hooks.py")
        r = subprocess.run([sys.executable, str(self.work / "tools" / "install_hooks.py"), "--login", "octo"],
                           cwd=self.work, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.git("config", "--get", "afkmode.login").stdout.strip(), "octo")


if __name__ == "__main__":
    unittest.main()

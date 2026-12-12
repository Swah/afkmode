"""The privacy scanner still flags what it guards against (CONTRIBUTING.md, "Testing").

If its patterns silently stopped matching, every commit would look clean: this plants one leak of each
kind and checks it is caught. The leaks are assembled at runtime so this file itself scans clean.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import privacy_scan as ps  # noqa: E402


def test_the_scanner_flags_each_kind_of_leak_and_nothing_else():
    leaks = {
        "secret:github-token": "token = " + "gh" + "p_" + "A" * 36,
        "personal-path": "see " + "C" + ":\\" + "Users" + "\\" + "bobsmith" + "\\proj",
        "email": "contact " + "bob" + "@" + "corp.test",
        "denylist": "My Secret Game rocks",
    }
    denylist = ps.compile_denylist(["secret game"])
    for kind, line in leaks.items():
        assert kind in [f.kind for f in ps.scan_text("x", line, denylist)], kind
    clean = "C" + ":\\Users\\you\\x and 12345+bob@users.noreply.github.com"
    assert ps.scan_text("x", clean, denylist) == []

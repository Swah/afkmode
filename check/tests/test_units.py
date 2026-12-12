from afkmode_check.debt import split_debt
from afkmode_check.diff import changed_ranges, rename_aliases, unchanged_lines
from afkmode_check.model import Finding
from afkmode_check.snapshot import Scope, Snapshot, materialize


def f(path, line, subject, rule="r", severity="error"):
    return Finding(path, line, rule, severity, subject, "m", "")


def snap(source, files=()):
    table = {p: "h" for p in source} | {p: "" for p in files}
    return Snapshot("/x", "s", table, dict(source))


def test_changed_ranges():
    assert changed_ranges("a\nb\nc\n", "a\nB\nc\nd\ne\n") == [[2, 2], [4, 5]]
    assert changed_ranges("a\nb\n", "a\n") == []
    assert changed_ranges("", "a\nb\n") == [[1, 2]]


def test_unchanged_lines_map_new_to_old():
    assert unchanged_lines("a\nb\nc", "x\nb\nc") == {2: 2, 3: 3}


def test_rename_aliases_need_unique_matches():
    old = snap({"a.txt": "one\ntwo\n", "b.txt": "one\ntwo\n"})
    new = snap({"c.txt": "one\ntwo\n"})
    assert rename_aliases(old, new) == {}  # two identical candidates is ambiguous
    old = snap({"a.txt": "\n".join(f"line {i}" for i in range(20))})
    new = snap({"z.txt": "\n".join(f"line {i}" for i in range(19)) + "\nedited"})
    assert rename_aliases(old, new) == {"z.txt": "a.txt"}


def test_split_debt_counts_occurrences_and_prefers_unchanged_lines():
    old = snap({"a.txt": "BAD x\nBAD x\n"})
    new = snap({"a.txt": "BAD x\nBAD x\nBAD x\n"})
    fresh, debt = split_debt([f("a.txt", 1, "x"), f("a.txt", 2, "x"), f("a.txt", 3, "x")],
                             [f("a.txt", 1, "x"), f("a.txt", 2, "x")], {}, old, new)
    assert [x.line for x in fresh] == [3] and len(debt) == 2


def test_scope_matching_and_identity():
    scope = Scope(("*.gd", "data/**"), ("data/tmp/**",), ("*.gd",))
    assert scope.selected("a/b.gd") and scope.selected("data/x.bin") and not scope.selected("data/tmp/x.bin")
    assert scope.is_content("a.gd") and not scope.is_content("data/x.bin")
    assert scope.identity() != Scope(("*.gd",), (), ("*.gd",)).identity()


def test_materialize_writes_content_and_placeholders(tmp_path):
    materialize(snap({"d/a.txt": "text\n"}, files=["bin/x.dat"]), tmp_path / "t")
    assert (tmp_path / "t/d/a.txt").read_text() == "text\n"
    assert (tmp_path / "t/bin/x.dat").read_bytes() == b""


def test_materialize_rejects_escaping_paths(tmp_path):
    import pytest
    from afkmode_check.model import CheckError
    with pytest.raises(CheckError):
        materialize(snap({"../evil.txt": "x"}), tmp_path / "t")

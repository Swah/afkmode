from afkmode_godot import resources

PATHS = {"scripts/a.gd", "scenes/main.tscn", "scripts/a.gd.uid"}


def subjects(source, paths=PATHS, calls=("preload",)):
    return [(h.path, h.line, h.subject) for h in resources.review(source, paths, calls)]


def test_missing_preload_and_present_one():
    source = {"x.gd": 'const A = preload("res://scripts/a.gd")\nconst B = preload("res://scripts/b.gd")\n'}
    assert subjects(source) == [("x.gd", 2, "scripts/b.gd")]


def test_multiline_call_and_single_quotes():
    source = {"x.gd": "var s = preload(\n  'res://gone.gd'\n)\n"}
    assert subjects(source) == [("x.gd", 1, "gone.gd")]


def test_comments_and_strings_do_not_act_like_code():
    source = {"x.gd": '# preload("res://gone.gd")\nvar t = """preload("res://gone.gd")"""\nvar u = "preload(\'res://gone.gd\')"\n'}
    assert subjects(source) == []


def test_dynamic_arguments_and_load_are_left_alone_by_default():
    source = {"x.gd": 'var a = preload(path)\nvar b = load("res://gone.gd")\nvar c = obj.preload("res://gone.gd")\n'}
    assert subjects(source) == []
    assert subjects(source, calls=("preload", "load")) == [("x.gd", 2, "gone.gd")]


def test_scene_ext_resource_paths_and_uid_excuse():
    scene = '[ext_resource type="Script" path="res://scripts/old.gd" id="1"]\n'
    assert subjects({"scenes/s.tscn": scene}) == [("scenes/s.tscn", 1, "scripts/old.gd")]
    moved = '[ext_resource type="Script" uid="uid://abc123" path="res://scripts/old.gd" id="1"]\n'
    source = {"scenes/s.tscn": moved, "scripts/a.gd.uid": "uid://abc123\n"}
    assert subjects(source) == []
    # Without the sidecar the UID is unknown, so the stale path is reported again.
    assert subjects({"scenes/s.tscn": moved}) == [("scenes/s.tscn", 1, "scripts/old.gd")]


def test_uid_from_scene_header_and_import_file():
    paths = PATHS | {"art/icon.png", "art/icon.png.import"}
    source = {
        "scenes/main.tscn": '[gd_scene format=3 uid="uid://scene1"]\n',
        "art/icon.png.import": '[remap]\nuid="uid://icon1"\n[deps]\n',
        "x.gd": 'var a = preload("uid://scene1")\nvar b = preload("uid://icon1")\nvar c = preload("uid://zzz")\n',
    }
    assert subjects(source, paths) == [("x.gd", 3, "uid://zzz")]


def test_uid_sidecar_of_a_deleted_file_is_ignored():
    source = {"scripts/gone.gd.uid": "uid://dead\n", "x.gd": 'var a = preload("uid://dead")\n'}
    assert subjects(source) == [("x.gd", 1, "uid://dead")]

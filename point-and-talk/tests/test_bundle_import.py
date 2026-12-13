"""A web recorder bundle comes from someone else's computer (CONTRIBUTING.md, "Testing"): it can never name a file
outside its own layout, and FFmpeg never guesses its media format, since a guessed HLS or concat demuxer would read
other local files or URLs into the video and from there into evidence."""

import hashlib
import json
import zipfile

import pytest

from afkmode_talk import bundle, media


def test_a_bundle_cannot_reach_files_outside_its_own_layout(monkeypatch, tmp_path):
    for name in ("../evil.webm", "media/../../evil.webm", "C:/x/media/s001-000001.webm", "/media/s001-000001.webm",
                 "media\\s001-000001.webm", "media/s001-000001.webm/../x", "manifest.json", None):
        with pytest.raises(bundle.BundleError):
            bundle.check_part_name(name)

    data = b"x"
    manifest = {"format": bundle.FORMAT, "version": 1, "started_at_unix": 1.0, "media": {"mime_type": "video/webm"},
                "parts": [{"path": "../evil.webm", "bytes": 1, "sha256": hashlib.sha256(data).hexdigest()}],
                "segments": [{"index": 1, "t0_unix": 1.0, "parts": ["../evil.webm"]}]}
    path = tmp_path / "bundle.zip"
    with zipfile.ZipFile(path, "w") as zf:
        zf.writestr("manifest.json", json.dumps(manifest))
        zf.writestr("../evil.webm", data)
    source = bundle._open(path)
    try:
        with pytest.raises(bundle.BundleError):
            bundle.read_manifest(source, 10 ** 9)
    finally:
        source.close()

    monkeypatch.setattr(media, "tool", lambda name: name)
    for ext in ("webm", "mp4"):
        args = bundle.remux_args(tmp_path / f"in.{ext}", ext, tmp_path / "out.mkv")
        assert args.count("-i") == 1 and args[args.index("-i") - 2] == "-f"

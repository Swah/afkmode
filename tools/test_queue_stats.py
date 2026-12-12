"""Observable local stats and export boundaries. No credentials or model calls."""
import json
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

QUEUE = Path(__file__).resolve().parents[1] / "queue" / "tools" / "queue"


def report(root, *args):
    return subprocess.check_output(
        [sys.executable, str(QUEUE / "queue_stats.py"), root, root, "owner/project", *args],
        text=True,
    )


def test_quota_coverage_across_retries_and_other_projects(tmp_path):
    directory = tmp_path / "cost-v1"
    directory.mkdir()

    def attempt(name, start, account="codex:test", **fields):
        def iso(seconds):
            return datetime.fromtimestamp(seconds, timezone.utc).isoformat()

        def reading(at, used):
            return dict(at=at, plan="pro", source="codex",
                        FiveHour=dict(used=used, reset=9000, minutes=300),
                        Weekly=dict(used=used, reset=99000, minutes=10080))

        item = dict(version=1, kind="attempt", id=name, run=name, issue=1, role="implement",
                    repo="owner/project", billing="subscription", provider="codex", account=account,
                    started=iso(start), ended=iso(start + 60), before=reading(start, 10),
                    after=reading(start + 60, 12), session="same", outcome="blocked",
                    prompt="private fixture", model="astra", tokens={"input": 100})
        item.update(fields)
        return item

    rows = [attempt("first", 100), attempt("retry", 200, resumed=True, role="fix"),
            attempt("other", 210, repo="owner/other"), attempt("switch", 210, "codex:second"),
            attempt("rounded", 300), attempt("stale", 430), attempt("missing", 500, after=None),
            attempt("stop", 600, ended=None, outcome=None, after=None)]
    rows[0]["after"]["Weekly"]["reset"] += 1
    rows[4]["after"]["Weekly"]["used"] = 10
    rows[5]["before"]["at"] = 390
    for index, row in enumerate(rows + rows[:1]):
        (directory / f"{index}.json").write_text(json.dumps(row))
    (tmp_path / "queue-ledger.jsonl").write_text(json.dumps(dict(kind="stop-now", run="stop")))
    (tmp_path / "task-cost-codex.json").write_text('[{"FiveHour": 50, "Weekly": 40}]')
    export = report(tmp_path, "--project=owner/project", "--json")
    data = json.loads(export)["attempts"]
    by_run = {r["run"]: r for r in data}
    assert len(data) == 7 and "private fixture" not in export
    assert by_run["first"]["FiveHour"] == 2 and by_run["first"]["Weekly"] is None
    assert by_run["retry"]["FiveHour"] is None and by_run["switch"]["FiveHour"] == 2
    assert by_run["rounded"]["Weekly_coverage"] == "resolution-limited"
    assert all(by_run[k]["Weekly"] is None for k in ("stale", "missing", "stop"))
    assert by_run["stop"]["terminal"] == "interrupted"


def test_windows_concurrent_receipts(tmp_path):
    if sys.platform != "win32":
        import pytest
        pytest.skip("queue requires Windows PowerShell")
    script = tmp_path / "writer.ps1"
    script.write_text("""
param($Queue, $Run)
$ErrorActionPreference = 'Stop'
$env:AGENT_QUEUE_SHARED_STATE = $PSScriptRoot
$env:AGENT_QUEUE_QUOTA_BLIND = '1'
foreach ($m in 'Common','Accounts') { . (Join-Path $Queue "AgentQueue.$m.ps1") }
$account = [pscustomobject]@{ Provider = 'codex'; Key = 'codex:test' }
$r = Start-QueueCostAttempt $account @{Model='astra'; Effort='medium'} $Run implement 1 '' high owner/project $PSScriptRoot
Complete-QueueCostAttempt $r $account @{Session='same'; Result=@{status='blocked'}; Usage=@{input=100}} 60
""")
    workers = [subprocess.Popen(["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
                                 "-File", script, QUEUE, str(i)]) for i in range(2)]
    assert [worker.wait(timeout=30) for worker in workers] == [0, 0]
    data = json.loads(report(tmp_path, "--json"))["attempts"]
    assert len(data) == 2 and sum(r["tokens"]["input"] for r in data) == 200

"""Read-only queue cost report. Never deserialize a worker's prose into the export."""
import argparse
import hashlib
import json
import math
import re
import statistics
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path

WINDOWS = {"FiveHour": 300, "Weekly": 10080}
FIELDS = "repo provider account billing plan model effort difficulty role".split()
TOKENS = "input cached cache_write output reasoning".split()


def tag(value):
    if (isinstance(value, str) and re.fullmatch(r"[\w.:-]{1,100}", value)
            and not re.match(r"gh[pousr]_|github_pat_|sk-|eyJ", value, re.I)):
        return value


def number(value):
    if type(value) in (int, float) and math.isfinite(value) and value >= 0:
        return value


def timestamp(value):
    # Windows writes 100 ns ticks. Python 3.10 accepts at most six places.
    return datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", value.replace("Z", "+00:00")))


def reading(raw):
    if not isinstance(raw, dict):
        return {}
    result = dict(at=number(raw.get("at")), source=tag(raw.get("source")),
                  plan=tag(raw.get("plan")), busy=raw.get("busy") is True)
    for key in WINDOWS:
        window = raw.get(key) or {}
        result[key] = {k: number(window.get(k)) for k in ("used", "reset", "minutes")}
    return result


def delta(row, key):
    if row["billing"] != "subscription":
        return None, "not-subscription"
    a, b = row["before"], row["after"]
    if not a or not b or not row["ended"]:
        return None, "missing"
    if not row["account"] or not a["source"]:
        return None, "unknown-source"
    if row.get("overlap") or a["busy"] or b["busy"]:
        return None, "overlap"
    if a["plan"] != b["plan"] or a["source"] != b["source"]:
        return None, "changed-plan/source"
    if not a["at"] or not b["at"] or not (0 <= timestamp(row["started"]).timestamp() - a["at"] <= 30
            and -1 <= b["at"] - timestamp(row["ended"]).timestamp() <= 30 and b["at"] > a["at"]):
        return None, "stale"
    for obs in (a, b):
        w = obs[key]
        if (not w["reset"] or w["used"] is None or
                (row["provider"] == "codex" and w["minutes"] != WINDOWS[key])):
            return None, "unknown-window"
        if w["used"] >= 100:
            return None, "exhausted"
    first, last = a[key], b[key]
    if first["reset"] != last["reset"] or last["reset"] <= b["at"] or first["used"] > last["used"]:
        return None, "reset"
    diff = last["used"] - first["used"]
    return (diff, "observed") if diff else (0, "resolution-limited")


def lines(path):
    if path.is_file():
        with path.open(encoding="utf-8-sig", errors="replace") as stream:
            for line in stream:
                try:
                    item = json.loads(line)
                    if isinstance(item, dict):
                        yield item
                except ValueError:
                    continue


def legacy(root, repo):
    # Older provider-only headroom files have no issue, account or clock. Never join them.
    judgments = set()
    for path in sorted(root.glob("usage/issue-*.jsonl")):
        for item in lines(path):
            run, issue = tag(item.get("run")), number(item.get("issue"))
            if not run or not issue:
                continue
            # Shared incident decisions wrote the same token totals to every affected issue.
            if run.startswith("judge-"):
                if run in judgments:
                    continue
                judgments.add(run)
            model = tag(item.get("model"))
            evidence = root / f"task-{issue}-{run}" / "task.md"
            effort = difficulty = None
            if evidence.is_file():
                with evidence.open(encoding="utf-8-sig", errors="replace") as stream:
                    header = stream.read(2048)
                hit = re.search(r"^- Runtime: .+ / model (\S+) / effort (\w+) / difficulty (\w+)\s*$", header, re.M)
                if hit:
                    difficulty = tag(hit[3])
                    if model == hit[1] and item.get("role") in ("implement", "fix"):
                        effort = tag(hit[2])
            yield dict(item, repo=repo, provider=item.get("runtime"), started=item.get("at"),
                       tokens=item.get("usage"), effort=effort, difficulty=difficulty, legacy=True,
                       active=60 * (number(item.get("minutes")) or 0),
                       id=hashlib.sha256(json.dumps(item, sort_keys=True).encode()).hexdigest())


def normalize(item):
    row = {k: tag(item.get(k)) for k in FIELDS + ["id", "run", "session", "outcome"]}
    repo = item.get("repo") or ""
    row["repo"] = repo if re.fullmatch(r"[\w.-]+/[\w.-]+", repo) else "unknown"
    row["issue"] = number(item.get("issue"))
    row["started"] = timestamp(item["started"]).isoformat()
    row["ended"] = timestamp(item["ended"]).isoformat() if item.get("ended") else None
    row["active"] = number(item.get("active"))
    row["resumed"] = item.get("resumed") is True
    row["legacy"] = item.get("legacy") is True
    row["before"], row["after"] = reading(item.get("before")), reading(item.get("after"))
    row["plan"] = row["before"].get("plan") or row["after"].get("plan")
    row["tokens"] = {k: number((item.get("tokens") or {}).get(k)) for k in TOKENS}
    row["basis"] = {"codex": "turn.completed (cached included in input)",
                    "claude": "result (cache separate)"}.get(row["provider"], "provider")
    row["period"] = "before" if row["started"][:10] < "2026-12-11" else "since"
    return row


def receipts(directories):
    tasks, attempts = {}, {}
    interruptions = {}
    for directory in directories:
        for path in (directory / "cost-v1").glob("*.json"):
            if path.name.startswith("probe-"):
                continue
            try:
                raw = json.loads(path.read_text(encoding="utf-8-sig"))
                if raw.get("version") != 1:
                    continue
                row = normalize(raw)
                if raw["kind"] == "stop":
                    interruptions[row["run"], row["issue"]] = timestamp(row["started"]).timestamp()
                elif raw["kind"] == "task":
                    tasks[row["repo"], row["run"]] = dict(
                        issue=row["issue"], started=row["started"], ended=row["ended"],
                        terminal=row["outcome"], published=raw.get("published") is True,
                        validation=raw.get("validation") is True, capacity=raw.get("capacity") is True,
                        gates=[x for x in raw.get("gates", []) if type(x) is bool],
                        wall=(timestamp(row["ended"]) - timestamp(row["started"])).total_seconds()
                        if row["ended"] else None)
                elif raw["kind"] == "attempt" and row["id"]:
                    attempts[row["id"]] = row
            except (OSError, ValueError, TypeError, KeyError, AttributeError):
                continue
    return tasks, attempts, interruptions


def load(shared, root, repo):
    recovered, stopped = {}, {}
    for entry in lines(root / "queue-ledger.jsonl"):
        kind = entry.get("kind")
        if kind in ("slot-end", "slot-recovered", "abort", "stop-issue", "stop-now", "budget-handover", "stop-issue-claim"):
            outcome = tag(entry.get("outcome")) if kind == "slot-end" else "interrupted"
            recovered[repo, entry.get("run")] = outcome
            try:
                stopped[repo, entry.get("run")] = timestamp(entry["at"]).timestamp()
            except (ValueError, KeyError, AttributeError):
                pass
    tasks, attempts, interruptions = receipts({shared, root})
    live = {(r["repo"], r["run"], r["role"]) for r in attempts.values()}
    for item in legacy(root, repo):
        if (repo, item["run"], item.get("role")) not in live:
            try:
                attempts[item["id"]] = normalize(item)
            except (ValueError, TypeError, KeyError, AttributeError):
                continue
    return join_costs(tasks, attempts, interruptions, recovered, stopped)


def join_costs(tasks, attempts, interruptions, recovered, stopped):
    # Detect overlaps before applying filters, including another project's entire nested run.
    previous = {}
    runs = defaultdict(dict)
    for row in sorted(attempts.values(), key=lambda x: x["before"].get("at") or timestamp(x["started"]).timestamp()):
        key = row["repo"], row["run"]
        row.update({k: v for k, v in tasks.get(key, {}).items() if k not in ("issue", "started", "ended")})
        issue_runs = runs[row["repo"], row["issue"]]
        if row["role"] in ("implement", "fix"):
            row["try"] = issue_runs.setdefault(row["run"], len(issue_runs) + 1)
        stop = interruptions.get((row["run"], row["issue"]))
        if stop and not row.get("terminal"):
            stopped[key] = stop
            row["terminal"] = "interrupted"
        if not row.get("terminal"):
            row["terminal"] = recovered.get(key)
        if not row["legacy"] and not row["outcome"]:
            row["outcome"] = "interrupted" if row["terminal"] else "unfinished"
        account = row["account"]
        if row["billing"] != "subscription" or not account:
            continue
        start = row["before"].get("at") or timestamp(row["started"]).timestamp()
        end = row["after"].get("at") or (timestamp(row["ended"]).timestamp() if row["ended"] else math.inf)
        if not row["ended"]:
            end = stopped.get(key, end)
        if account in previous:
            until, other = previous[account]
            if start < until:
                other["overlap"] = row["overlap"] = True
            if end <= until:
                continue
        previous[account] = end, row
    for row in attempts.values():
        for name in WINDOWS:
            row[name], row[name + "_coverage"] = delta(row, name)
    return list(attempts.values())


def describe(values):
    values = sorted(x for x in values if x is not None)
    if not values:
        return "n=0"
    stats = statistics.mean(values), statistics.median(values), values[math.ceil(.75 * len(values)) - 1]
    return f"n={len(values)} " + "/".join(f"{x:.2f}" for x in stats) + (" (sparse)" if len(values) < 5 else "")


def report(rows):
    print("Local attempt history | mean/median/p75 | before/since 2026-12-11")
    print("Quota in percentage points. External use and reporting lag cannot be excluded.")
    groups = defaultdict(list)
    for row in rows:
        groups[tuple(row[k] or "unknown" for k in ["period"] + FIELDS)].append(row)
    for group, samples in sorted(groups.items()):
        print(" | ".join(group))
        runs = {s["run"]: s for s in samples}
        done = {s["issue"] for s in samples if s["terminal"] == "done" and not s.get("validation")}
        verified = {s["issue"] for s in samples if s["terminal"] == "done" and s.get("published") and not s.get("validation")}
        failures = sum(s["terminal"] in ("blocked", "failed", "interrupted", "crashed") for s in runs.values())
        terminal = [s for s in runs.values() if s["terminal"] and not s.get("validation")]
        rate = f"{sum(s['terminal'] == 'done' for s in terminal)/len(terminal):.0%}" if terminal else "unknown"
        print(f"  {len(samples)} attempts, {len(runs)} runs, {len(done)} completed issues, "
              f"{len(verified)} verified, {failures} failed runs, success/run {rate}, "
              f"{sum(s['resumed'] or s['role']=='fix' for s in samples)} resumed/fix attempts")
        print("  outcomes", dict(Counter(s["outcome"] for s in samples)),
              "retries", sum(s.get("try", 1) > 1 for s in runs.values()),
              "capacity stops", sum(bool(s.get("capacity")) for s in runs.values()),
              "sessions", len({s["session"] for s in samples if s["session"]}))
        print("  active seconds", describe(s["active"] for s in samples), "wall seconds", describe(s.get("wall") for s in runs.values()))
        print("  " + "  ".join(k + " " + describe(s["tokens"][k] for s in samples) for k in TOKENS))
        if samples[0]["billing"] == "subscription":
            for name in WINDOWS:
                covered = [s[name] for s in samples if s[name + "_coverage"] == "observed"]
                print(" ", name, describe(covered), dict(Counter(s[name + "_coverage"] for s in samples)))
    if not rows:
        print("No matching history.")
    else:
        report_cost(rows)


def report_cost(rows):
    """Include unsuccessful retries and auxiliary roles in the matching subscription pool."""
    pools = defaultdict(list)
    for row in rows:
        if row["billing"] == "subscription":
            pools[tuple(row[k] or "unknown" for k in
                        ("period", "repo", "provider", "plan", "difficulty"))].append(row)
    for group, samples in sorted(pools.items()):
        print("Selected work | " + " | ".join(group))
        verified = {s["issue"] for s in samples if s["terminal"] == "done"
                    and s.get("published") and not s.get("validation")}
        for name in WINDOWS:
            covered = [s[name] for s in samples if s[name + "_coverage"] == "observed"]
            total = sum(covered)
            print(f"  {name} {len(covered)}/{len(samples)} positive readings, "
                  f"{total:.2f} observed pp including failed attempts")
            if (len(covered) == len(samples) and len(verified) >= 5 and "unknown" not in group
                    and all(s["terminal"] for s in samples)):
                print(f"  {total/len(verified):.2f} pp/verified issue, "
                      f"estimated {100*len(verified)/total:.1f} issues/100 pp")
            else:
                print("  insufficient coverage for normalized cost")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("shared", "root", "repo"):
        parser.add_argument(key)
    for key in ("from", "to", "date", "project", "model", "effort", "difficulty", "account", "plan", "billing", "role"):
        parser.add_argument("--" + key)
    parser.add_argument("--billing-kind", dest="billing")
    parser.add_argument("--workload", dest="difficulty")
    parser.add_argument("--audit", action="store_true", help="print the machine-wide weekly audit without filing")
    parser.add_argument("--json", action="store_true")
    args = vars(parser.parse_args())
    if args["audit"]:
        from queue_audit import show
        return show(Path(args["shared"]), Path(args["root"]), args["repo"], args["json"])
    rows = load(Path(args["shared"]), Path(args["root"]), args["repo"])
    args["repo"] = args["project"]
    selected = [r for r in rows if (args["date"] or args["from"] or "") <= r["started"][:10] <= (args["date"] or args["to"] or "9999")
                and all(not args.get(k) or (r[k] or "unknown").lower() == args[k].lower() for k in FIELDS)]
    if args["json"]:
        print(json.dumps({"version": 1, "attempts": selected}, allow_nan=False))
    else:
        report(selected)


if __name__ == "__main__":
    main()

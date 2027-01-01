"""Machine-wide queue audit. No network, writes, task packets or legacy usage."""
import json
import re
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path
from statistics import median

from queue_stats import join_costs, lines, number, receipts, tag, timestamp

WEEK = 7 * 86400
MIN_LOSS = 1800
WAITS = {
    "low disk space": r"low disk|MinFreeDiskGB|insufficient disk",
    "leftover work folder": r"\bworktree\b|leftover work folder",
    "no reviewer free": r"no reviewer|reviewer.*(busy|unavailable)|independent review (waiting|deferred)",
    "no account with quota": r"no account|no subscription|quota|hard reserve|headroom|cooling down",
    "other wait": r"",
}
AVOIDABLE = ("low disk space", "leftover work folder", "crashed")
STOPS = ("abort", "stop-issue", "stop-now", "stop-issue-claim", "budget-handover")
CLASSES = ("budget", "gate", "gate-timeout", "failed", "no-result", "blocked", "scope-refused",
           "map-proof", "review", "publish", "loop", "long-process", "quiet", "task_blocked",
           "infrastructure_blocked", "source_failed", "owner_review", "model", "login", "capacity",
           "abort", "stop-issue", "stop-now", "slot-recovered", "other")


def seconds(value):
    return timestamp(value).timestamp()


def date(at):
    return datetime.fromtimestamp(at, timezone.utc).isoformat(timespec="seconds")


def wait_type(reason):
    return next(name for name, pattern in WAITS.items() if re.search(pattern, reason, re.I))


def failure_class(row):
    parts = str(row.get("failure_class") or row.get("blocker_class") or row.get("signature") or "").lower().split(":")
    if parts[0] == "blocked" and len(parts) > 1:
        parts.pop(0)
    if parts[0] in CLASSES:
        return parts[0]
    return {"budget-handover": "budget", "stop-issue-claim": "stop-issue",
            "stop-issue": "stop-issue", "abort": "abort", "stop-now": "stop-now",
            "slot-recovered": "slot-recovered"}.get(row.get("kind"), "other")


def ledger(projects):
    for root, repo in projects.items():
        for row in lines(root / "queue-ledger.jsonl"):
            try:
                at = seconds(row["at"])
            except (ValueError, KeyError, AttributeError, OverflowError, OSError):
                continue
            yield at, repo, row


def running_time(intervals, start, end):
    busy, cursor = 0, start
    for a, b in sorted(intervals):
        busy += max(0, min(b, end) - max(a, cursor))
        cursor = max(cursor, b)
    return busy


def compare_models(groups):
    # One sample per issue, attributed to its first implementer, including retries.
    samples = defaultdict(lambda: defaultdict(list))
    for (repo, _), rows in groups.items():
        rows.sort(key=lambda r: r["started_at"])
        first, last = rows[0], rows[-1]
        if (not first["model"] or not first["difficulty"] or repo == "unknown"
                or last["terminal"] not in ("done", "blocked", "crashed", "interrupted")
                or any(r["active"] is None for r in rows)):
            continue
        published = any(r.get("published") for r in rows)
        first_pass = any(r.get("published") and r["run"] == first["run"] for r in rows)
        quota = sum(r["Weekly"] for r in rows) if all(r["Weekly"] is not None for r in rows) else None
        samples[repo, first["difficulty"]][first["model"]].append(
            (sum(r["active"] for r in rows), first_pass, quota, published))

    comparisons = []
    for (repo, difficulty), models in sorted(samples.items()):
        stats = []
        for model, tasks in sorted(models.items()):
            if len(tasks) < 20:
                continue
            measured = [t for t in tasks if t[2] is not None]
            published = sum(t[3] for t in measured)
            stats.append(dict(model=model, n=len(tasks), active=median(t[0] for t in tasks),
                              first=round(100 * sum(t[1] for t in tasks) / len(tasks), 1),
                              quota=sum(t[2] for t in measured) / published if published else None,
                              measured=len(measured), publications=published))
        if len(stats) < 2:
            continue
        use_quota = all(m["quota"] is not None for m in stats)
        metrics = ("active", "quota") if use_quota else ("active",)
        scale = {k: max(m[k] for m in stats) or 1 for k in metrics}
        stats.sort(key=lambda m: (sum(m[k] / scale[k] for k in metrics), -m["first"]))
        comparisons.append(dict(project=repo, difficulty=difficulty, models=stats,
                                recommendation=stats[0]["model"], quotaWeighted=use_quota))
    return comparisons


def audit(shared, root, repo, now):
    projects = {root: repo}
    registry = shared / "projects.json"
    if registry.is_file():
        for entry in json.loads(registry.read_text(encoding="utf-8-sig")).values():
            if isinstance(entry, dict) and entry.get("root"):
                path = Path(entry["root"])
                projects[path] = entry.get("repository") or projects.get(path) or str(path)
    tasks, attempts, interruptions = receipts({shared, *projects})
    weeks = [dict(start=date(now - i * WEEK), end=date(now - (i - 1) * WEEK),
                  waste={}, observations=0) for i in (2, 1)]
    bounds = [(now - 2 * WEEK, now - WEEK), (now - WEEK, now)]
    for week in weeks:
        for name in (*WAITS, "crashed", "blocked", "interrupted", "another run", "fix round"):
            week["waste"][name] = dict(count=0, seconds=0, stretches=0, classes={},
                                        avoidable=name in AVOIDABLE)

    def observe(at):
        i = next((i for i, (a, b) in enumerate(bounds) if a <= at < b), None)
        if i is not None:
            weeks[i]["observations"] += 1
        return i

    # Each retry confirms the preceding interval. A claim or change of cause ends it.
    waiting = {}

    def finish_wait(key, end):
        name, start, last = waiting.pop(key)
        for i, (a, b) in enumerate(bounds):
            duration = min(b, last if end is None else end) - max(a, start)
            if duration > 0 or a <= start < b:
                item = weeks[i]["waste"][name]
                item["stretches"] += 1
                item.setdefault("durations", []).append(round(max(0, duration)))
                item["seconds"] += max(0, duration)

    starts, stops, outcomes, issues, classes = {}, {}, {}, {}, {}
    rounds = defaultdict(list)
    latest_class = {}
    for key, task in tasks.items():
        starts[key] = seconds(task["started"])
        issues[key] = task["issue"]
        if task["ended"]:
            stops[key] = seconds(task["ended"])
            outcomes[key] = task["terminal"]
        elif (key[1], task["issue"]) in interruptions:
            stops[key] = interruptions[key[1], task["issue"]]
            outcomes[key] = "interrupted"

    for at, project, row in sorted(ledger(projects), key=lambda x: x[0]):
        if at > now:
            continue
        kind = row.get("kind")
        if kind == "event" and row.get("signature"):
            for n in row.get("issues") or []:
                latest_class[project, n] = failure_class(row)
            continue
        issue = number(row.get("issue"))
        if not issue or kind not in ("slot-start", "slot-end", "slot-recovered", "round-start", *STOPS):
            continue
        task = project, issue
        key = project, tag(row.get("run")) or f"issue-{issue}"
        if kind == "slot-start" and row.get("start") not in (None, "claimed", "handover"):
            continue
        if kind == "slot-end" and row.get("outcome") == "wait":
            name = wait_type(str(row.get("reason", "")))
            if task in waiting and waiting[task][0] != name:
                finish_wait(task, at)
            waiting[task] = name, waiting.get(task, (None, at))[1], at
            i = observe(at)
            if i is not None:
                weeks[i]["waste"][name]["count"] += 1
            continue
        if task in waiting:
            finish_wait(task, at)
        issues[key] = issue
        if kind == "slot-start":
            starts.setdefault(key, at)
            latest_class.pop(task, None)
        elif kind == "round-start":
            starts.setdefault(key, at)
            rounds[key].append(at)
        else:
            outcome = "crashed" if kind == "slot-recovered" else (
                "interrupted" if kind in STOPS else row.get("outcome"))
            if outcomes.get(key) == "interrupted" and outcome != "done":
                continue
            outcomes[key], stops[key] = outcome, at
            classes[key] = failure_class(row)
            if classes[key] == "other":
                classes[key] = latest_class.get(task, "other")
    for task in list(waiting):
        finish_wait(task, None)

    groups = defaultdict(list)
    fixes = defaultdict(float)
    for row in join_costs(tasks, attempts, interruptions, outcomes, stops):
        if row["role"] not in ("implement", "fix") or not row["issue"]:
            continue
        key = row["repo"], row["run"]
        task = row["repo"], row["issue"]
        row["started_at"] = seconds(row["started"])
        groups[task].append(row)
        starts[key] = min(starts.get(key, row["started_at"]), row["started_at"])
        issues[key] = row["issue"]
        if row["ended"] and key not in tasks and key not in outcomes:
            stops[key] = max(stops.get(key, 0), seconds(row["ended"]))
        if row["role"] == "fix":
            fixes[key] += row["active"] or 0

    seen, counted = set(), set()
    intervals = []
    for key in sorted(issues, key=lambda k: starts.get(k, stops.get(k, now))):
        task = key[0], issues[key]
        end = stops.get(key, now)
        start = starts.get(key, end)
        intervals.append((start, end))
        i = observe(end) if key in stops else None
        if i is not None:
            waste = weeks[i]["waste"]
            outcome = outcomes.get(key)
            if outcome in ("crashed", "blocked", "interrupted"):
                item = waste[outcome]
                item["count"] += 1
                item["seconds"] += max(0, end - start)
                cls = classes.get(key, "other")
                failure = item["classes"].setdefault(cls, dict(count=0, seconds=0))
                failure["count"] += 1
                failure["seconds"] += round(max(0, end - start))
            rework = {}
            if task in seen:
                rework["another run"] = end - start
            if key in fixes:
                rework["fix round"] = fixes[key]
            elif len(rounds[key]) > 1:
                rework["fix round"] = end - rounds[key][1]
            for name, duration in rework.items():
                item = waste[name]
                if (i, task, name) not in counted:
                    item["count"] += 1
                    counted.add((i, task, name))
                item["seconds"] += max(0, duration)
        seen.add(task)
    for week, (a, b) in zip(weeks, bounds):
        week["idle"] = WEEK - running_time(intervals, a, b)
        for item in week["waste"].values():
            item["seconds"] = round(item["seconds"])

    enough = all(w["observations"] for w in weeks)
    current = weeks[1]["waste"]
    def largest(names):
        best = max(names, key=lambda k: current[k]["seconds"])
        return best if enough and current[best]["seconds"] else None

    candidate = largest(AVOIDABLE)
    return dict(weeks=weeks, enough=enough, biggest=largest(current),
                candidate=candidate if candidate and current[candidate]["seconds"] >= MIN_LOSS else None,
                comparisons=compare_models(groups))


def show(shared, root, repo, as_json):
    result = audit(shared, root, repo, datetime.now(timezone.utc).timestamp())
    if as_json:
        print(json.dumps(result, allow_nan=False))
        return
    for week in result["weeks"]:
        print(f'{week["start"]} to {week["end"]}')
        for name, item in week["waste"].items():
            detail = f', stretches: {item["stretches"]}' if name in WAITS else ""
            if item["stretches"] > 1:
                detail += " (" + ", ".join(f"{s}s" for s in item["durations"]) + ")"
            detail += "".join(f', {k}={v["count"]} ({v["seconds"]}s)' for k, v in sorted(item["classes"].items()))
            print(f'  {name}: {item["count"]}{detail}, {item["seconds"]}s'
                  f' ({"avoidable" if item["avoidable"] else "report only"})')
        print(f'  No task running: {week["idle"]/3600:.2f}h (report only)')
    if result["enough"]:
        print("Biggest waste:", result["biggest"] or "none measured")
        print("Repair candidate:", result["candidate"] or "none above threshold")
    else:
        print("Not enough data to rank waste.")
    print("Models received different tasks. All recorded history, minimum 20 finished tasks each.")
    if not result["comparisons"]:
        print("Not enough data to compare models.")
    for group in result["comparisons"]:
        basis = "time and quota" if group["quotaWeighted"] else "time only"
        print(f'{group["project"]} / {group["difficulty"]}: recommend {group["recommendation"]} ({basis})')
        for m in group["models"]:
            quota = "unknown" if m["quota"] is None else f'{m["quota"]:.3f}%'
            print(f'  {m["model"]} n={m["n"]}, median active {m["active"]:.0f}s, '
                  f'first-run publication {m["first"]}%, weekly quota/publication {quota} '
                  f'({m["measured"]} measured, {m["publications"]} published)')

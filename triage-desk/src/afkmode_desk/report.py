"""The owner's choices as Markdown, for the agent that acts on them. One text for the page's Report button and for
``afkmode desk report``; its wording (verdict headings, note and frame labels) comes from the set."""
from __future__ import annotations

from .contract import DeskSet


def report(desk_set: DeskSet, data: dict) -> str:
    s = desk_set.data
    decisions = data.get("decisions", {})
    items = s["items"]
    decided = sum(1 for i in items if decisions.get(i["id"], {}).get("verdict"))
    lines = [f"# Triage of {s['id']}", ""]
    if s["record"]:
        lines.append(f"- record: {s['record']}")
    lines += [f"- saved: {data.get('updated') or 'never'}; {'marked done' if data.get('done') else 'NOT marked done'}",
              f"- decided: {decided} of {len(items)}", ""]
    if (data.get("general") or "").strip():
        lines += ["## General notes", "", data["general"].strip(), ""]
    verdicts = {v["id"]: v for v in s["verdicts"]}
    order = list(verdicts) + [""]
    groups: dict = {v: [] for v in order}
    for item in items:
        d = decisions.get(item["id"], {})
        v = d.get("verdict", "")
        groups.setdefault(v if v in verdicts else "", []).append((item, d))
    editable = [f["id"] for f in s["fields"] if f["edit"]]
    for v in order:
        members = groups.get(v) or []
        if not members:
            continue
        heading = verdicts[v]["heading"] if v else "Not decided"
        lines += [f"## {heading} ({len(members)})", ""]
        for item, d in members:
            bits = [f"- **{item['id']}** {item['title']}"]
            if d.get("target"):
                spec = (verdicts.get(d.get("verdict", "")) or {}).get("target") or {}
                bits.append(f"  - {spec.get('report') or 'target:'} {d['target']}")
            changed = d.get("fields", {})
            for key in editable:
                if changed.get(key) and changed[key] != item["fields"].get(key, ""):
                    bits.append(f"  - {key}: {item['fields'].get(key, '')} -> {changed[key]}")
            notes = d.get("notes", {})
            for note in s["notes"]:
                if (notes.get(note["id"]) or "").strip():
                    bits.append(f"  - {note['report']}: {notes[note['id']].strip()}")
            frames = [f for f in d.get("frames", []) if f.get("file")]
            if frames:
                bits.append(f"  - {s['frames']['report']}: "
                            + "; ".join(f"{f['file']} | {f.get('caption', '').strip()}" for f in frames))
            if d.get("flags"):
                bits.append("  - flags: " + ", ".join(d["flags"]))
            lines += bits
        lines.append("")
    return "\n".join(lines)

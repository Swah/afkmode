"""The code-map queries. Each returns ``(data for --json, plain-text lines)`` from a synced index."""
from __future__ import annotations

import posixpath
import re
import sqlite3
from collections import Counter, defaultdict

from afkmode_core.config import ConfigError


DEFAULT_LIMIT = 50
MAP_LIMIT = 150
PARTIAL_LIMIT = 10  # partial name matches listed next to exact ones
SITE_LABELS = {"emit": "emit", "connect": "connect", "await": "await", "connection": "scene"}


def _snake(name: str) -> str:
    return re.sub(r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", "_", name).lower()


class Project:
    """The project-wide view that single files cannot give: names, inheritance and resolved UIDs."""

    def __init__(self, con: sqlite3.Connection):
        self.con = con
        self.files = {r["path"]: dict(r) for r in con.execute("SELECT * FROM files ORDER BY path")}
        self.uids = {}
        for path, row in self.files.items():
            if row["uid"]:
                self.uids[row["uid"]] = path.removesuffix(".uid")
        self.scripts = {p: r for p, r in self.files.items() if p.endswith(".gd")}
        self.classes = {r["class_name"]: p for p, r in self.scripts.items() if r["class_name"]}
        self.mounts: dict[str, dict[str, str]] = defaultdict(dict)  # scene -> node -> script
        self.mount_lines: dict[tuple[str, str], int] = {}
        for r in con.execute("SELECT f.path, r.func, r.target, r.line FROM refs r JOIN files f ON f.id=r.file_id"
                             " WHERE r.kind='script' ORDER BY r.line"):
            self.mounts[r["path"]][r["func"]] = self.resolve(r["target"])
            self.mount_lines[r["path"], r["func"]] = r["line"]
        self.autoloads = []
        self.autoload_scripts = {}
        for r in con.execute("SELECT * FROM symbols WHERE kind='autoload' ORDER BY line"):
            target = self.resolve(r["signature"])
            self.autoloads.append({"name": r["name"], "path": target, "enabled": r["doc"] != "disabled", "line": r["line"]})
            self.autoload_scripts[r["name"]] = self.mounts.get(target, {}).get(".", target)
        self.bases = {p: self.base(r["extends"]) for p, r in self.scripts.items()}
        self.children = defaultdict(list)
        for path, base in self.bases.items():
            if base:
                self.children[base].append(path)

    def resolve(self, target: str) -> str:
        return self.uids.get(target, target)

    def base(self, extends: str) -> str | None:
        """The project script a class extends; None for an engine class."""
        if extends.startswith("res://"):
            return extends[6:]
        return self.uids.get(extends) or self.classes.get(extends.split(".")[0])

    def ancestors(self, path: str) -> list[str]:
        found: list[str] = []
        while (path := self.bases.get(path)) and path not in found:
            found.append(path)
        return found

    def label(self, path: str) -> str:
        return (self.files.get(path) or {}).get("class_name") or posixpath.basename(path)

    def owner(self, name: str) -> str | None:
        """The script behind a class or autoload name."""
        return self.classes.get(name) or self.autoload_scripts.get(name)

    def target(self, name: str) -> str:
        """A file named by path, class, autoload or unique file name."""
        path = posixpath.normpath(name.replace("\\", "/").removeprefix("res://"))
        if path in self.files:
            return path
        if owner := self.owner(name) or self.uids.get(name):
            return owner
        matches = [p for p in self.files if p.endswith("/" + path)]
        if len(matches) == 1:
            return matches[0]
        raise ConfigError(f"'{name}' is ambiguous: {', '.join(matches[:10])}" if matches
                          else f"no indexed script, scene or class named '{name}' (for a function or signal, use callers or signals)")

    def match(self, site: sqlite3.Row, owner: str) -> str:
        """Whether a use belongs to ``owner``'s member: 'yes', 'no' or 'maybe' (untyped receiver)."""
        receiver, path = site["receiver"], site["path"]
        if site["kind"] == "connection":
            other = self.resolve(receiver)
            return "maybe" if not other else "yes" if owner in (other, *self.ancestors(other)) else "no"
        if receiver in ("", "self", "super"):
            if site["kind"] == "string":
                return "maybe"
            if owner in (path, *self.ancestors(path)):
                return "yes"
            return "maybe" if path in self.ancestors(owner) else "no"
        known = self.owner(site["type"] or receiver)
        if known is None:
            return "maybe"
        if owner in (known, *self.ancestors(known)):
            return "yes"
        return "maybe" if known in self.ancestors(owner) else "no"


def _more(lines: list[str], total: int, shown: int, hint: str = "--limit N") -> None:
    if total > shown:
        lines.append(f"... and {total - shown} more ({hint})")


def _split(project: Project, query: str) -> tuple[str, str | None]:
    """``Owner.member`` when Owner is a class or autoload; the owner's script is the second value."""
    query = query.strip().removesuffix("()")
    owner, dot, member = query.rpartition(".")
    if dot and member:
        path = project.owner(owner)
        if path is None:
            raise ConfigError(f"no class or autoload named '{owner}'")
        return member, path
    return query, None


# ---- map --------------------------------------------------------------------------------------

def project_map(con, limit=None, prefix: str | None = None, hierarchy=False, compact=False):
    project = Project(con)
    limit = MAP_LIMIT if limit is None else limit
    prefix = "" if not prefix else posixpath.normpath(prefix.replace("\\", "/").removeprefix("res://"))
    prefix = "" if prefix == "." else prefix

    def inside(path: str) -> bool:
        return not prefix or path == prefix or path.startswith(prefix + "/")

    counts: dict[int, Counter] = defaultdict(Counter)
    for r in con.execute("SELECT file_id, kind, COUNT(*) n FROM symbols GROUP BY file_id, kind"):
        counts[r["file_id"]][r["kind"].split()[-1]] += r["n"]

    def blurb(row) -> str:
        if row["doc"]:
            return row["doc"]
        n = counts[row["id"]]
        found = [f"{n[k]} {k}{'s' if n[k] > 1 else ''}" for k in ("signal", "export", "func") if n[k]]
        return f"({', '.join(found)})" if found else ""

    def entry(path: str, indent: str, full_path: bool) -> str:
        row = project.scripts[path]
        base = row["extends"]
        if base.startswith(("res://", "uid://")):
            base = project.label(project.bases.get(path) or base)
        name, file = row["class_name"], posixpath.basename(path)
        text = indent + (name or file) + (f" ({base})" if base and not full_path else "")
        if full_path:
            text += f" [{path}]"
        elif name and _snake(name) + ".gd" != file:
            text += f" [{file}]"
        about = "" if compact else blurb(row)
        return text + (f": {about}" if about else "")

    scripts = [p for p in project.scripts if inside(p)]
    scenes = [p for p in project.files if p.endswith(".tscn") and inside(p)]
    mounted = {p: list(dict.fromkeys(project.mounts[p].values())) for p in scenes if project.mounts.get(p)}
    autoloads = [a for a in project.autoloads if not prefix or inside(a["path"])]
    main = con.execute("SELECT target FROM refs WHERE kind='main_scene'").fetchone()
    main_scene = project.resolve(main["target"]) if main else None

    data = {"scripts_total": len(scripts), "scenes_total": len(scenes), "main_scene": main_scene,
            "autoloads": autoloads[:limit], "scenes": [{"path": p, "scripts": mounted[p]} for p in list(mounted)[:limit]]}
    lines = [f"{len(scripts)} scripts, {len(scenes)} scenes" + (f" under {prefix}/" if prefix else "")
             + (f"; main scene {main_scene}" if main_scene and not prefix else "")]
    if autoloads:
        lines.append("Autoloads:")
        lines += [f"  {a['name']} -> {a['path']}" + ("" if a["enabled"] else " (no global name)") for a in autoloads[:limit]]
        _more(lines, len(autoloads), limit)
    if mounted:
        lines.append("Scenes -> scripts:")
        for path in list(mounted)[:limit]:
            shown = [project.label(s) for s in mounted[path]]
            lines.append(f"  {path} -> {', '.join(shown[:6])}" + (f" +{len(shown) - 6}" if len(shown) > 6 else ""))
        _more(lines, len(mounted), limit)

    order: list[tuple[str, int]] = []
    if hierarchy:
        lines.append("Class hierarchy (Class [path]):")
        chosen, done = set(scripts), set()

        def descend(path: str, depth: int) -> None:
            if path in done:
                return
            done.add(path)
            order.append((path, depth))
            for child in sorted(project.children[path], key=project.label):
                if child in chosen:
                    descend(child, depth + 1)

        roots = defaultdict(list)
        for path in scripts:
            if project.bases[path] not in chosen:
                base = project.bases[path]
                roots[project.label(base) if base else project.scripts[path]["extends"] or "RefCounted"].append(path)
        shown = 0
        for base in sorted(roots):
            start = len(order)
            for path in sorted(roots[base], key=project.label):
                descend(path, 1)
            if shown < limit:
                lines.append(base)
                lines += [entry(p, "  " * d, True) for p, d in order[start:start + limit - shown]]
                shown = min(limit, len(order))
        for path in scripts:  # an inheritance cycle has no root
            descend(path, 0)
    else:
        lines.append("Scripts (file = snake_case of the class unless in [ ]):")
        order = [(p, 0) for p in sorted(scripts, key=lambda p: (posixpath.dirname(p), p))]
        folder = None
        for path, _ in order[:limit]:
            if posixpath.dirname(path) != folder:
                folder = posixpath.dirname(path)
                lines.append(f"{folder or '.'}/")
            lines.append(entry(path, "  ", False))
    data["scripts"] = [{"path": p, "class_name": project.scripts[p]["class_name"], "extends": project.scripts[p]["extends"],
                        "summary": blurb(project.scripts[p]), **({"depth": d} if hierarchy else {})} for p, d in order[:limit]]
    if len(order) > limit:
        rest = Counter(posixpath.dirname(p) or "." for p, _ in order[limit:])
        lines.append(f"... and {len(order) - limit} more scripts (--path DIR, --limit N): "
                     + ", ".join(f"{d}/ {n}" for d, n in rest.most_common(20)))
    data["truncated"] = max(len(order), len(mounted), len(autoloads)) > limit
    return data, lines


# ---- symbol -----------------------------------------------------------------------------------

def _symbol_rows(con, project: Project, name: str | None = None, owner: str | None = None) -> list[dict]:
    rows = []
    where, values = (" WHERE s.name=?", (name,)) if name else ("", ())
    for r in con.execute("SELECT f.path, s.* FROM symbols s JOIN files f ON f.id=s.file_id" + where
                         + " ORDER BY f.path, s.line", values):
        if owner and r["path"] != owner:
            continue
        script = project.files[r["path"]]["class_name"]
        inside = r["owner"] or (script if r["kind"] != "class" else "")
        rows.append({"path": r["path"], "line": r["line"], "end_line": r["end_line"], "kind": r["kind"],
                     "name": r["name"], "owner": inside,
                     "signature": project.resolve(r["signature"]) if r["kind"] == "autoload" else r["signature"], "doc": r["doc"]})
    return rows


def _symbol_line(row: dict) -> str:
    place = f"{row['path']}:{row['line']}"
    if row["kind"].endswith("func") and row["end_line"] > row["line"]:
        place += f"-{row['end_line']}"
    if row["kind"] == "class":
        what = f"class {row['name']}" + (f" ({row['signature']})" if row["signature"] else "")
    elif row["kind"] == "autoload":
        what = f"autoload {row['name']} -> {row['signature']}"
    elif row["kind"] == "export":
        what = row["signature"] + (f" [in {row['owner']}]" if row["owner"] else "")
    else:
        what = f"{row['kind']} {row['owner'] + '.' if row['owner'] else ''}{row['signature']}"
    return f"{place} {what}" + (f"  ## {row['doc']}" if row["doc"] and row["kind"] != "autoload" else "")


def symbol(con, query: str, limit=None):
    project = Project(con)
    name, owner = _split(project, query)
    wanted = name.lower()
    ranked = []
    for row in _symbol_rows(con, project, owner=owner):
        found = row["name"].lower()
        if wanted in found:
            rank = 0 if row["name"] == name else 1 if found == wanted else 2 if found.startswith(wanted) else 3
            ranked.append((rank, row))
        elif row["kind"] == "class" and wanted == posixpath.basename(row["path"]).lower().removesuffix(".gd"):
            ranked.append((1, row))
    # An inherited member is declared by an ancestor.
    if owner and not any(rank < 2 for rank, _ in ranked):
        for base in project.ancestors(owner):
            ranked += [(0, r) for r in _symbol_rows(con, project, name, base)]
    ranked.sort(key=lambda item: item[0])
    exact = sum(rank < 2 for rank, _ in ranked)
    shown = limit if limit is not None else min(DEFAULT_LIMIT, exact + PARTIAL_LIMIT) if exact else DEFAULT_LIMIT
    rows = [row for _, row in ranked[:shown]]
    lines = [_symbol_line(r) for r in rows] or [f"no symbol matches '{query}'"]
    _more(lines, len(ranked), shown, "partial matches; --limit N" if exact and shown >= exact else "--limit N")
    return {"query": query, "total": len(ranked), "truncated": len(ranked) > shown, "results": rows}, lines


# ---- callers ----------------------------------------------------------------------------------

def _sites(con, where: str, values: tuple) -> list[sqlite3.Row]:
    return con.execute("SELECT f.path, r.* FROM refs r JOIN files f ON f.id=r.file_id WHERE " + where
                       + " ORDER BY f.path, r.line", values).fetchall()


def _site(project: Project, site: sqlite3.Row, certainty: str = "yes") -> dict:
    scene = not site["path"].endswith(".gd")
    return {"path": site["path"], "line": site["line"], "kind": site["kind"], "in": "" if scene else site["func"],
            "text": site["text"], "certain": certainty == "yes"}


def _site_line(row: dict) -> str:
    return (f"{row['path']}:{row['line']}" + (f" in {row['in']}" if row["in"] else "")
            + ("" if row["certain"] else " (?)") + f": {row['text']}")


def callers(con, query: str, limit=None):
    project = Project(con)
    limit = DEFAULT_LIMIT if limit is None else limit
    name, owner = _split(project, query)
    declared = _symbol_rows(con, project, name, owner)
    if owner and not declared:  # inherited: the uses belong to the declaring class
        for base in project.ancestors(owner):
            if declared := _symbol_rows(con, project, name, base):
                owner = base
                break
    found: dict[tuple, dict] = {}
    for site in _sites(con, "(r.name=? AND r.kind IN ('call','ref','string','track','use','emit','connect','await','connection'))"
                            " OR (r.target=? AND r.kind IN ('connect','connection','use'))", (name, name)):
        certainty = "yes"
        if owner:
            if site["kind"] == "use":
                known = project.owner(site["name"])
                if site["target"] != name:
                    continue
                certainty = "maybe" if known is None else "yes" if owner in (known, *project.ancestors(known)) else "no"
            elif site["kind"] == "connection" and site["target"] == name:
                listener = project.resolve(site["func"])
                certainty = "maybe" if not listener else "yes" if owner in (listener, *project.ancestors(listener)) else "no"
            elif site["kind"] == "track" or site["kind"] == "connect" and site["target"] == name:
                certainty = "yes" if owner in (site["path"], *project.ancestors(site["path"])) else "maybe"
            else:
                certainty = project.match(site, owner)
        if certainty != "no":
            row = _site(project, site, certainty)
            key = (row["path"], row["line"]) if row["path"].endswith(".gd") else (row["path"], row["line"], row["text"])
            if key not in found or row["certain"] and not found[key]["certain"]:
                found[key] = row
    for row in declared:  # `extends "res://..."` and scenes name a class by file
        if row["kind"] == "class" and not row["owner"]:
            for child in project.children[row["path"]]:
                if project.scripts[child]["extends"].startswith(("res://", "uid://")):
                    found.setdefault((child, 0), {"path": child, "line": 1, "kind": "extends", "in": "", "certain": True,
                                                  "text": f"extends \"{project.scripts[child]['extends']}\""})
            for scene, nodes in project.mounts.items():
                for node, script in nodes.items():
                    if script == row["path"]:
                        found[(scene, node)] = {"path": scene, "line": project.mount_lines[scene, node], "kind": "script", "in": "", "certain": True,
                                                "text": f"script of node {node}"}
    declarations = {(d["path"], d["line"]) for d in declared}
    rows = sorted((r for r in found.values() if (r["path"], r["line"]) not in declarations or r["kind"] == "script"),
                  key=lambda r: (r["path"], r["line"]))
    lines = ["declared: " + _symbol_line(d) for d in declared[:5]]
    _more(lines, len(declared), 5, f"symbol {name}")
    if len([d for d in declared if d["kind"].endswith("func")]) > 1:
        lines.append("several declarations share this name; Class.name narrows the list")
    lines += [f"{len(rows)} use{'' if len(rows) == 1 else 's'}" + (", (?) = receiver type unknown" if any(not r["certain"] for r in rows[:limit]) else "")]
    lines += [_site_line(r) for r in rows[:limit]]
    _more(lines, len(rows), limit)
    return {"query": query, "declarations": declared, "total": len(rows), "truncated": len(rows) > limit,
            "results": rows[:limit]}, lines


def _handler(con, project: Project, site: sqlite3.Row) -> str:
    """``path:line`` of the function a connection calls, when the listening script is known."""
    name = site["target"]
    if site["kind"] == "connection":
        script = project.resolve(site["func"])
    elif re.search(rf"[\w)\]]\s*\.\s*{re.escape(name)}\b", site["text"].replace("self.", "")):
        return ""  # a method of another object
    else:
        script = site["path"]
    for path in (script, *project.ancestors(script)) if name and script else ():
        for row in _symbol_rows(con, project, name, path):
            if row["kind"].endswith("func"):
                return f"{path}:{row['line']}"
    return ""


# ---- signals ----------------------------------------------------------------------------------

def signals(con, query: str | None = None, limit=None):
    project = Project(con)
    limit = DEFAULT_LIMIT if limit is None else limit
    kinds = tuple(SITE_LABELS)
    if query is None:
        declared = [r for r in _symbol_rows(con, project) if r["kind"] == "signal"]
        sites = defaultdict(list)
        for site in _sites(con, f"r.kind IN {kinds}", ()):
            sites[site["name"]].append(site)
        shared = Counter(r["name"] for r in declared)
        rows = []
        for row in declared:
            mine = [s for s in sites[row["name"]] if shared[row["name"]] == 1 or project.match(s, row["path"]) != "no"]
            emitters = sum(s["kind"] == "emit" for s in mine)
            unsure = sum(s["kind"] != "emit" and project.match(s, row["path"]) == "maybe" for s in mine) if shared[row["name"]] > 1 else 0
            rows.append({**row, "emitters": emitters, "listeners": len(mine) - emitters - unsure, "possible_listeners": unsure})
        lines = [f"{len(rows)} signals (emit sites / listeners" + (", +N? = N more may listen, receiver type unknown)" if any(r["possible_listeners"] for r in rows) else ")")]
        lines += [f"{r['path']}:{r['line']} {r['owner'] + '.' if r['owner'] else ''}{r['signature']}  "
                  f"{r['emitters']}/{r['listeners']}" + (f"+{r['possible_listeners']}?" if r["possible_listeners"] else "") + (f"  ## {r['doc']}" if r["doc"] else "") for r in rows[:limit]]
        _more(lines, len(rows), limit)
        return {"total": len(rows), "truncated": len(rows) > limit, "results": rows[:limit]}, lines
    name, owner = _split(project, query)
    declared = [r for r in _symbol_rows(con, project, name, owner) if r["kind"] == "signal"]
    if owner and not declared:
        for base in project.ancestors(owner):
            if declared := [r for r in _symbol_rows(con, project, name, base) if r["kind"] == "signal"]:
                owner = base
                break
    rows = []
    for site in _sites(con, f"r.name=? AND r.kind IN {kinds}", (name,)):
        certainty = project.match(site, owner) if owner else "yes"
        if certainty == "no":
            continue
        rows.append({**_site(project, site, certainty), "handler": site["target"],
                     "handler_at": _handler(con, project, site) if site["target"] else ""})
    lines = ["declared: " + _symbol_line(d) for d in declared] or [f"no project signal named '{name}' (an engine signal, or none)"]
    if len(declared) > 1:
        lines.append("several classes declare this signal; Class.name narrows the list")
    shown = rows[:limit]
    if any(r["handler_at"] for r in shown):
        lines.append("(=> where the handler is declared)")
    for title, group in (("emitted", ("emit",)), ("connected in scripts", ("connect", "await")), ("connected in scenes", ("connection",))):
        total = sum(r["kind"] in group for r in rows)
        lines.append(f"{title} ({total}):" if total else f"{title}: none")
        lines += ["  " + _site_line(r) + (f"  => {r['handler_at']}" if r["handler_at"] else "") for r in shown if r["kind"] in group]
    _more(lines, len(rows), limit)
    return {"query": query, "declarations": declared, "total": len(rows), "truncated": len(rows) > limit, "results": shown}, lines


# ---- deps -------------------------------------------------------------------------------------

def deps(con, query: str, limit=None):
    project = Project(con)
    limit = DEFAULT_LIMIT if limit is None else limit
    path = project.target(query)
    row = project.files[path]
    outgoing, incoming = {}, {}
    names: dict[str, set[str]] = defaultdict(set)
    for name, script in [*project.classes.items(), *project.autoload_scripts.items()]:
        names[script].add(name)
    for site in _sites(con, "r.kind IN ('preload','load','path','ext_resource','autoload','main_scene')", ()):
        # The engine prefers the UID, which survives a move.
        target = project.uids.get(site["receiver"]) if site["kind"] == "ext_resource" else None
        target = target or project.resolve(site["target"])
        if site["path"] == path:
            outgoing.setdefault(target, {"path": target, "line": site["line"], "via": site["kind"]})
        elif target == path:
            incoming.setdefault(site["path"], {"path": site["path"], "line": site["line"], "via": site["kind"]})
    for scene, nodes in project.mounts.items():
        for node, script in nodes.items():
            if script == path and scene in incoming:
                incoming[scene]["via"] = f"script of {node}"
    parents = set(project.ancestors(path)[:1])
    children = sorted(project.children.get(path, []))
    for site in _sites(con, "r.kind='use'", ()):
        script = project.owner(site["name"])
        if site["path"] == path and script not in (None, path, *parents):
            outgoing.setdefault(script, {"path": script, "line": site["line"], "via": f"uses {site['name']}"})
        elif site["path"] != path and site["name"] in names[path] and site["path"] not in children:
            incoming.setdefault(site["path"], {"path": site["path"], "line": site["line"], "via": f"uses {site['name']}"})
    for scene, group in ((path, outgoing),) if path in project.mounts else ():
        for node, script in project.mounts[scene].items():
            if script in group:
                group[script]["via"] = f"script of {node}"
    out, into = (sorted(g.values(), key=lambda d: d["path"]) for g in (outgoing, incoming))
    data = {"path": path, "class_name": row["class_name"], "extends": row["extends"], "summary": row["doc"],
            "extends_path": next(iter(parents), None), "subclasses": children[:limit],
            "outgoing": out[:limit], "incoming": into[:limit], "outgoing_total": len(out), "incoming_total": len(into),
            "truncated": max(len(out), len(into), len(children)) > limit}
    lines = [path + (f" class {row['class_name']}" if row["class_name"] else "") + (f": {row['doc']}" if row["doc"] else "")]
    if path.endswith(".gd"):
        lines.append(f"extends: {row['extends'] or 'RefCounted'}" + (f" ({next(iter(parents))})" if parents else ""))
        lines.append("subclasses: " + (", ".join(f"{project.label(c)} ({c})" for c in children[:limit]) or "none"))
        _more(lines, len(children), limit)
    for title, group in (("depends on", out), ("used by", into)):
        lines.append(f"{title} ({len(group)}):" if group else f"{title}: none")
        for d in group[:limit]:
            place = f"{d['path']}:{d['line']}" if title == "used by" else d["path"]
            missing = " MISSING" if d["path"].endswith((".gd", ".tscn", ".tres")) and d["path"] not in project.files else ""
            lines.append(f"  {place} [{d['via']}]{missing}")
        _more(lines, len(group), limit)
    return data, lines


# ---- index ------------------------------------------------------------------------------------

def status(con, stats, location: str):
    kinds = Counter({r["kind"]: r["n"] for r in con.execute("SELECT kind, COUNT(*) n FROM symbols GROUP BY kind")})
    files = Counter("project.godot" if r["path"] == "project.godot" else "." + r["path"].rsplit(".", 1)[-1]
                    for r in con.execute("SELECT path FROM files"))
    uses = con.execute("SELECT COUNT(*) FROM refs").fetchone()[0]
    data = {"database": location, "in_memory": stats.memory, "files": dict(files), "symbols": dict(kinds), "references": uses,
            "sync": {"parsed": stats.parsed, "removed": stats.removed, "ms": round(stats.seconds * 1000, 1)}}
    lines = [f"database: {location}" + (" (not writable: this call used memory)" if stats.memory else ""),
             "files: " + (", ".join(f"{n} {k}" for k, n in sorted(files.items())) or "none"),
             "symbols: " + (", ".join(f"{n} {k}" for k, n in sorted(kinds.items())) or "none") + f"; {uses} references",
             f"sync: {stats.parsed} parsed, {stats.removed} removed, {data['sync']['ms']} ms"]
    return data, lines

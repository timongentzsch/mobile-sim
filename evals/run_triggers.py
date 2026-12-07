#!/usr/bin/env python3
"""Trigger evals: does an agent load a skill for the prompts in evals/triggers.json?

    python3 evals/run_triggers.py [--harness claude|codex] [--split train|test|holdout|all]
                                  [--runs 3] [--jobs 3] [SKILL_DIR ...]

Each SKILL_DIR holds a SKILL.md and, optionally, evals/triggers.json (default: this
repository). Every SKILL_DIR is installed as written, in place of the user-installed skill
of the same name, so neighbouring skills can be tested together; queries come from every
SKILL_DIR that has a triggers.json. Each query runs headless in an empty temporary git
repository and stops as soon as the skill is loaded (Skill tool call or a read of its
SKILL.md), after --max-tools other tool calls, or after --timeout seconds. Runs stop early
once a query's verdict (trigger rate >= 0.5) can no longer change; --all-runs disables that.

Isolation:
  claude  --setting-sources project,local skips ~/.claude/skills (a user skill would hide a
          project skill of the same name); ~/.claude/settings.json is passed with --settings
          so model, effort and plugins stay the user's; the other user skills are copied into
          the temporary project so the competition stays the same. --permission-mode dontAsk
          refuses anything not allowed in advance.
  codex   the user copies of the tested skills are disabled with -c skills.config (by path);
          the candidates go into the temporary project's .agents/skills. Sandbox read-only.
"""
import argparse
import concurrent.futures as cf
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HOME = Path.home()
SKILL_READ = re.compile(r"([\w.-]+)/SKILL\.md")


def skill_name(skill_md):
    m = re.search(r"^name:\s*(\S+)\s*$", Path(skill_md).read_text(), re.M)
    if not m:
        sys.exit(f"{skill_md}: no name in frontmatter")
    return m.group(1)


def user_skills(root):
    """name -> SKILL.md for the skills installed under root (symlinks followed)."""
    found = {}
    for top, dirs, files in os.walk(root, followlinks=True):
        dirs[:] = [d for d in dirs if not d.startswith(".")]
        if "SKILL.md" in files:
            found.setdefault(skill_name(Path(top) / "SKILL.md"), Path(top) / "SKILL.md")
            dirs[:] = []
    return found


def make_project(harness, candidates):
    proj = Path(tempfile.mkdtemp(prefix="trigger-eval-"))
    subprocess.run(["git", "init", "-q", str(proj)], check=True)
    skills = proj / (".claude/skills" if harness == "claude" else ".agents/skills")
    installed = dict(candidates)
    if harness == "claude":  # user skills are not loaded: bring the others along
        for name, md in user_skills(HOME / ".claude/skills").items():
            installed.setdefault(name, md)
    for name, md in installed.items():
        (skills / name).mkdir(parents=True, exist_ok=True)
        shutil.copy(md, skills / name / "SKILL.md")
    return proj


def command(harness, query, candidates):
    if harness == "claude":
        cmd = ["claude", "-p", query, "--output-format", "stream-json", "--verbose",
               "--setting-sources", "project,local", "--permission-mode", "dontAsk",
               "--no-session-persistence"]
        settings = HOME / ".claude/settings.json"
        return cmd + (["--settings", str(settings)] if settings.exists() else [])
    off = []
    for name in candidates:
        for root in (HOME / ".agents/skills", HOME / ".codex/skills"):
            md = root / name / "SKILL.md"
            if md.exists():
                off += [md, md.resolve()]
    cfg = ",".join(f'{{path="{p}",enabled=false}}' for p in dict.fromkeys(off))
    return ["codex", "exec", "--json", "--ephemeral", "-s", "read-only",
            "-c", f"skills.config=[{cfg}]", query]


def events(harness, line):
    """(kind, value) pairs from one output line: ('skill', name), ('tool', name), ('error', msg)."""
    try:
        d = json.loads(line)
    except ValueError:
        return []
    out = []
    if harness == "claude":
        if d.get("type") == "assistant":
            for c in d["message"].get("content", []):
                if c.get("type") != "tool_use":
                    continue
                inp = c.get("input", {})
                if c["name"] == "Skill":
                    out.append(("skill", str(inp.get("skill", "")).split(":")[-1]))
                    continue
                m = SKILL_READ.search(json.dumps(inp))
                out.append(("skill", m.group(1)) if m else ("tool", c["name"]))
        elif d.get("type") == "result" and d.get("is_error"):
            out.append(("error", str(d.get("result") or d.get("subtype"))[:200]))
    else:
        item = d.get("item", {})
        if d.get("type") == "item.started" and item.get("type") == "command_execution":
            m = SKILL_READ.search(item.get("command", ""))
            out.append(("skill", m.group(1)) if m else ("tool", "command"))
        elif d.get("type") in ("error", "turn.failed"):
            out.append(("error", json.dumps(d.get("error", d.get("message", d)))[:200]))
    return out


def run_once(harness, query, target, candidates, proj, args):
    proc = subprocess.Popen(command(harness, query, candidates), cwd=proj, text=True,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, start_new_session=True)
    timer = threading.Timer(args.timeout, proc.kill)
    timer.start()
    loaded, tools, error = [], 0, None
    try:
        for line in proc.stdout:
            for kind, value in events(harness, line):
                if kind == "skill":
                    loaded.append(value)
                elif kind == "tool":
                    tools += 1
                else:
                    error = value
            if target in loaded or tools >= args.max_tools or error:
                break
    finally:
        timer.cancel()
        try:
            os.killpg(proc.pid, 9)
        except OSError:  # already gone
            pass
        proc.wait()
    if error and target not in loaded:
        return {"error": error}
    return {"triggered": target in loaded, "loaded": loaded}


def wait_for_load(limit):
    while os.getloadavg()[0] > limit:
        print(f"  load {os.getloadavg()[0]:.1f} > {limit}, waiting", file=sys.stderr)
        time.sleep(20)


def decided(runs, total):
    hits = sum(r["triggered"] for r in runs)
    need = total / 2  # rate >= 0.5
    return hits >= need or hits + (total - len(runs)) < need


def score(rows):
    tp = sum(r["should_trigger"] and r["triggered"] for r in rows)
    fp = sum(not r["should_trigger"] and r["triggered"] for r in rows)
    fn = sum(r["should_trigger"] and not r["triggered"] for r in rows)
    p = tp / (tp + fp) if tp + fp else 1.0
    r = tp / (tp + fn) if tp + fn else 1.0
    return p, r, sum(x["should_trigger"] == x["triggered"] for x in rows), len(rows)


def main():
    here = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("skill_dirs", nargs="*", type=Path, default=[here])
    ap.add_argument("--harness", choices=["claude", "codex"], default="claude")
    ap.add_argument("--split", choices=["train", "test", "holdout", "all"], default="all")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--all-runs", action="store_true", help="always run --runs times")
    ap.add_argument("--jobs", type=int, default=3, help="sessions at once")
    ap.add_argument("--max-load", type=float, default=15, help="wait while the 1-min load is above")
    ap.add_argument("--max-tools", type=int, default=3, help="stop after this many other tool calls")
    ap.add_argument("--timeout", type=int, default=150, help="seconds per session")
    ap.add_argument("--only", help="regex: run only queries matching it")
    ap.add_argument("--out", type=Path, help="write results as JSON")
    args = ap.parse_args()

    candidates, queries = {}, []
    for d in args.skill_dirs:
        name = skill_name(d / "SKILL.md")
        candidates[name] = d / "SKILL.md"
        tj = d / "evals/triggers.json"
        if tj.exists():
            for q in json.loads(tj.read_text())["queries"]:
                if args.split in ("all", q["split"]) and (not args.only or re.search(args.only, q["query"])):
                    queries.append({**q, "skill": name, "runs": []})
    proj = make_project(args.harness, candidates)
    print(f"{len(queries)} queries, {args.harness}, project {proj}", file=sys.stderr)

    sessions, lock = 0, threading.Lock()
    with cf.ThreadPoolExecutor(args.jobs) as pool:
        for rnd in range(args.runs):
            todo = [q for q in queries if args.all_runs or not q["runs"] or not decided(q["runs"], args.runs)]
            futures = {}
            for q in todo:
                wait_for_load(args.max_load)
                futures[pool.submit(run_once, args.harness, q["query"], q["skill"], candidates, proj, args)] = q
            for f in cf.as_completed(futures):
                q, res = futures[f], f.result()
                with lock:
                    sessions += 1
                if "error" in res:
                    print(f"  error: {res['error']}", file=sys.stderr)
                    continue
                q["runs"].append(res)
                print(f"  r{rnd + 1} {'T' if res['triggered'] else '-'} {q['skill']}: {q['query'][:70]}"
                      f"{'  ' + ','.join(res['loaded']) if res['loaded'] else ''}", file=sys.stderr)
    shutil.rmtree(proj, ignore_errors=True)

    rows = []
    for q in queries:
        n = len(q["runs"])
        hits = sum(r["triggered"] for r in q["runs"])
        rows.append({"skill": q["skill"], "split": q["split"], "query": q["query"],
                     "should_trigger": q["should_trigger"], "hits": hits, "runs": n,
                     "rate": hits / n if n else None, "triggered": n > 0 and hits / n >= 0.5,
                     "loaded": sorted({s for r in q["runs"] for s in r["loaded"]})})
    for r in rows:
        ok = "n/a " if not r["runs"] else "ok  " if r["should_trigger"] == r["triggered"] else "MISS"
        print(f"{ok} {r['skill']:<13} {r['split']:<5} want={'T' if r['should_trigger'] else '-'} "
              f"{r['hits']}/{r['runs']}  {r['query'][:80]}")
    for name in candidates:
        for split in ("train", "test", "holdout"):
            sel = [r for r in rows if r["skill"] == name and r["split"] == split and r["runs"]]
            if sel:
                p, rc, ok, n = score(sel)
                print(f"{name} {split}: precision {p:.2f} recall {rc:.2f} ({ok}/{n} pass)")
    print(f"{sessions} sessions", file=sys.stderr)
    if args.out:
        args.out.write_text(json.dumps({"harness": args.harness, "sessions": sessions, "rows": rows}, indent=1))


if __name__ == "__main__":
    main()

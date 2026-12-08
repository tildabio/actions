#!/usr/bin/env python3
"""Resolve the conflicts of a cherry-pick that is stopped mid-pick, one model call to resolve and one to check.

Run in the work tree, with the conflicted files written in diff3 style (merge.conflictStyle=diff3):

    resolve.py --diff original.diff --rules risk.json --report report.json -- <conflicted file>...

The model only ever writes the text between conflict markers: everything outside them is the merge's own result, so
a resolution cannot touch code that did not conflict. Cost is bounded before any call (MAX_HUNKS, MAX_CHARS) and
every doubt ends the same way: exit 1, files untouched, and the caller falls back to what it did before.

Exit 0: every conflict resolved and checked; the files are rewritten and the report says so.
"""
import argparse
import json
import os
import re
import subprocess
import sys

MODEL = os.environ.get("RESOLVE_MODEL", "claude-opus-5-5")
EFFORT = os.environ.get("RESOLVE_EFFORT", "medium")
MAX_HUNKS = int(os.environ.get("RESOLVE_MAX_HUNKS", "12"))
MAX_CHARS = int(os.environ.get("RESOLVE_MAX_CHARS", "120000"))
CONTEXT_LINES = 40
PRICES = {"claude-opus-5-5": (4.0, 20.0), "claude-sonnet-5-5": (2.0, 10.0), "claude-haiku-5-5": (0.1, 0.5)}  # $/MTok

MARK = re.compile(r"^(<{7}|\|{7}|={7}|>{7})( .*)?$")


class GiveUp(Exception):
    pass


def parse(text):
    """Split a diff3-style conflicted file into ("text", str) and ("conflict", ours, base, theirs) segments."""
    segs, buf, state, parts = [], [], "text", None
    for line in text.splitlines(keepends=True):
        m = MARK.match(line.rstrip("\r\n"))
        kind = m.group(1)[0] if m else None
        if state == "text" and kind == "<":
            segs.append(("text", "".join(buf)))
            buf, state, parts = [], "ours", {}
        elif state == "ours" and kind == "|":
            parts["ours"], buf, state = "".join(buf), [], "base"
        elif state == "base" and kind == "=":
            parts["base"], buf, state = "".join(buf), [], "theirs"
        elif state == "theirs" and kind == ">":
            segs.append(("conflict", parts["ours"], parts["base"], "".join(buf)))
            buf, state = [], "text"
        elif kind and state != "text":
            raise GiveUp("conflict markers out of order (nested conflict, or not diff3 style)")
        else:
            buf.append(line)
    if state != "text":
        raise GiveUp("unterminated conflict")
    segs.append(("text", "".join(buf)))
    return segs


def tier(paths, rules):
    """high beats low; a path no rule names is medium. The tier of a set is its highest."""
    def rx(glob):
        out, i = "", 0
        while i < len(glob):
            if glob.startswith("**/", i):
                out, i = out + "(?:.*/)?", i + 3
            elif glob.startswith("**", i):
                out, i = out + ".*", i + 2
            elif glob[i] == "*":
                out, i = out + "[^/]*", i + 1
            elif glob[i] == "?":
                out, i = out + "[^/]", i + 1
            else:
                out, i = out + re.escape(glob[i]), i + 1
        return re.compile(out + r"\Z")

    def hit(path, key):
        return any(rx(g).match(path) for g in rules.get(key, []))

    tiers = ["high" if hit(p, "high") else "low" if hit(p, "low") else "medium" for p in paths]
    return next((t for t in ("high", "medium", "low") if t in tiers), "medium")


SYSTEM = """You work on merge conflicts left by a git cherry-pick of one merged pull request onto a release branch.

For each conflict you get three versions of the same lines: BASE (before the pull request), INCOMING (after the pull \
request, the change being picked) and TARGET (the release branch, which has drifted from BASE on its own), with the \
lines around them. The correct result applies the pull request's change, BASE to INCOMING, on top of TARGET: it keeps \
everything TARGET changed that the pull request did not mean to change, and it does not carry over code that exists \
only because of other work on the source branch that the release branch does not have, unless the pull request's own \
change needs it."""

RESOLVE_TASK = """Resolve every conflict above.

`resolved` replaces the conflict exactly: whole lines, the file's own indentation, no conflict markers, no commentary.
Set `confident` to false when the right result depends on something you cannot see, when the two sides want \
incompatible behaviour, or when resolving it properly needs changes outside the conflict. A person takes over then, \
which is always better than a guess."""

VERIFY_TASK = """Someone else resolved the conflicts above. Check each proposed resolution below.

A resolution is ok only if it is the correct result as defined: nothing TARGET had is lost unless the pull request \
removed it, nothing is brought in from the source branch beyond what the pull request changed, and the lines are \
syntactically whole in their surroundings. If you are not sure, it is not ok.

"""

RESOLVE_SCHEMA = {
    "type": "object",
    "properties": {"resolutions": {"type": "array", "items": {
        "type": "object",
        "properties": {"id": {"type": "integer"}, "resolved": {"type": "string"},
                       "confident": {"type": "boolean"}, "rationale": {"type": "string"}},
        "required": ["id", "resolved", "confident", "rationale"], "additionalProperties": False}}},
    "required": ["resolutions"], "additionalProperties": False}

VERIFY_SCHEMA = {
    "type": "object",
    "properties": {"verdicts": {"type": "array", "items": {
        "type": "object",
        "properties": {"id": {"type": "integer"}, "ok": {"type": "boolean"}, "reason": {"type": "string"}},
        "required": ["id", "ok", "reason"], "additionalProperties": False}}},
    "required": ["verdicts"], "additionalProperties": False}


def ask(system, material, task, schema, usage):
    """One structured call: `material` (the same bytes in both calls, so the second reads it from the prompt cache)
    then `task`. RESOLVE_LLM_CMD (a `claude`-compatible CLI) is for local runs without an API key."""
    cmd = os.environ.get("RESOLVE_LLM_CMD")
    if cmd:
        r = subprocess.run([cmd, "-p", "--model", MODEL, "--output-format", "json", "--system-prompt", system,
                            "--json-schema", json.dumps(schema), "--max-budget-usd", "2",
                            "--tools", "", "--strict-mcp-config", "--setting-sources", ""],
                           input=material + task, capture_output=True, text=True, timeout=900)
        for line in reversed(r.stdout.splitlines()):
            if line.startswith("{"):
                d = json.loads(line)
                usage["cost_usd"] += d.get("total_cost_usd") or 0
                if d.get("structured_output") is None:
                    raise GiveUp(f"model call failed: {str(d.get('result'))[:200]}")
                return d["structured_output"]
        raise GiveUp(f"model call failed: {(r.stderr or r.stdout)[-200:]}")

    import anthropic
    # ANTHROPIC_BASE_URL may point at the LiteLLM gateway; these headers are what its usage log attributes spend by.
    ref = os.environ.get("RESOLVE_REF", "")
    client = anthropic.Anthropic(timeout=300.0, max_retries=2, default_headers={
        "x-tilda-job": "ci.cherry_pick", "x-tilda-agent-type": "cherry-pick-resolver", "x-tilda-trigger": "background",
        "x-tilda-operation": "cherry_pick_" + ("resolve" if schema is RESOLVE_SCHEMA else "verify"),
        **({"x-tilda-session-id": ref, "x-correlation-id": ref} if ref else {})})
    req = dict(
        model=MODEL, max_tokens=16000, system=system,
        messages=[{"role": "user", "content": [
            {"type": "text", "text": material, "cache_control": {"type": "ephemeral"}},
            {"type": "text", "text": task}]}],
        output_config={"effort": EFFORT, "format": {"type": "json_schema", "schema": schema}})
    try:
        try:
            r = client.beta.messages.create(**req, betas=["server-side-fallback-2026-07-01"], fallbacks="default")
        except anthropic.BadRequestError:
            r = client.messages.create(**req)    # a gateway that does not pass the fallback beta through
    except anthropic.APIError as e:
        raise GiveUp(f"model call failed: {type(e).__name__}: {str(e)[:200]}")
    price = PRICES.get(MODEL, PRICES["claude-opus-5-5"])
    u = r.usage
    read, write = getattr(u, "cache_read_input_tokens", 0) or 0, getattr(u, "cache_creation_input_tokens", 0) or 0
    usage["input_tokens"] += u.input_tokens + read + write
    usage["output_tokens"] += u.output_tokens
    usage["cost_usd"] += ((u.input_tokens + 0.1 * read + 1.25 * write) * price[0] + u.output_tokens * price[1]) / 1e6
    if r.stop_reason != "end_turn":
        raise GiveUp(f"model stopped with {r.stop_reason}")
    return json.loads(next(b.text for b in r.content if b.type == "text"))


def block(title, text):
    return f"<{title}>\n{text}</{title}>\n" if text else f"<{title}/>\n"


def run(files, diff, rules, ask=ask):
    """Returns the report; rewrites the files only when every conflict is resolved and checked."""
    usage = {"input_tokens": 0, "output_tokens": 0, "cost_usd": 0.0}
    report = {"resolved": False, "verified": False, "tier": tier(files, rules), "reason": "", "hunks": [], "usage": usage}
    try:
        parsed, hunks = {}, []
        for path in files:
            try:
                with open(path, encoding="utf-8", newline="") as f:
                    parsed[path] = parse(f.read())
            except UnicodeDecodeError:
                raise GiveUp(f"{path} is not text")
            for i, seg in enumerate(parsed[path]):
                if seg[0] == "conflict":
                    before = "".join(parsed[path][i - 1][1].splitlines(keepends=True)[-CONTEXT_LINES:])
                    after = "".join(parsed[path][i + 1][1].splitlines(keepends=True)[:CONTEXT_LINES])
                    hunks.append({"id": len(hunks), "path": path, "seg": i, "ours": seg[1], "base": seg[2],
                                  "theirs": seg[3], "before": before, "after": after})
            if not any(s[0] == "conflict" for s in parsed[path]):
                raise GiveUp(f"{path} has no conflict markers (not a content conflict)")
        if len(hunks) > MAX_HUNKS:
            raise GiveUp(f"{len(hunks)} conflicts, more than {MAX_HUNKS}")

        material = block("pull_request_diff", diff) + "".join(
            f"<conflict id=\"{h['id']}\" file=\"{h['path']}\">\n" + block("lines_before", h["before"])
            + block("BASE", h["base"]) + block("INCOMING", h["theirs"]) + block("TARGET", h["ours"])
            + block("lines_after", h["after"]) + "</conflict>\n" for h in hunks)
        if len(material) > MAX_CHARS:
            raise GiveUp(f"conflicts and diff are {len(material)} characters, more than {MAX_CHARS}")

        got = {r["id"]: r for r in ask(SYSTEM, material, RESOLVE_TASK, RESOLVE_SCHEMA, usage)["resolutions"]}
        for h in hunks:
            r = got.get(h["id"])
            if not r:
                raise GiveUp(f"no resolution for conflict {h['id']} in {h['path']}")
            if not r["confident"]:
                raise GiveUp(f"{h['path']}: {r['rationale']}")
            text = r["resolved"]
            if any(MARK.match(l) for l in text.splitlines()):
                raise GiveUp(f"resolution for {h['path']} still has conflict markers")
            if text and not text.endswith("\n") and (h["ours"] + h["theirs"]).endswith("\n"):
                text += "\n"
            h["resolved"], h["rationale"] = text, r["rationale"]

        proposed = "".join(f"<resolution id=\"{h['id']}\">\n{h['resolved']}</resolution>\n" for h in hunks)
        verdicts = {v["id"]: v for v in ask(SYSTEM, material, VERIFY_TASK + proposed, VERIFY_SCHEMA, usage)["verdicts"]}
        for h in hunks:
            v = verdicts.get(h["id"])
            if not v or not v["ok"]:
                raise GiveUp(f"check rejected {h['path']}: {v['reason'] if v else 'no verdict'}")

        for path, segs in parsed.items():
            mine = {h["seg"]: h["resolved"] for h in hunks if h["path"] == path}
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write("".join(mine[i] if s[0] == "conflict" else s[1] for i, s in enumerate(segs)))
        report.update(resolved=True, verified=True,
                      hunks=[{"path": h["path"], "rationale": h["rationale"]} for h in hunks])
    except GiveUp as e:
        report["reason"] = str(e)
    usage["cost_usd"] = round(usage["cost_usd"], 4)
    return report


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--diff", required=True)
    p.add_argument("--rules", required=True)
    p.add_argument("--report", required=True)
    p.add_argument("files", nargs="+")
    a = p.parse_args()
    try:
        with open(a.rules) as f:
            rules = json.load(f)
    except (OSError, ValueError):
        rules = {}
    with open(a.diff, encoding="utf-8", errors="replace") as f:
        diff = f.read()
    report = run(a.files, diff, rules)
    with open(a.report, "w") as f:
        json.dump(report, f, indent=1)
    print(f"resolved={report['resolved']} tier={report['tier']} cost=${report['usage']['cost_usd']} {report['reason']}")
    sys.exit(0 if report["resolved"] else 1)


if __name__ == "__main__":
    main()

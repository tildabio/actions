import importlib.util
import pathlib

import pytest

spec = importlib.util.spec_from_file_location("resolve", pathlib.Path(__file__).with_name("resolve.py"))
resolve = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resolve)

CONFLICT = """top
<<<<<<< HEAD
target line
||||||| parent of abc (pr)
base line
=======
incoming line
>>>>>>> abc (pr)
bottom
"""


def fake(resolutions=None, verdicts=None):
    calls = []

    def ask(system, material, task, schema, usage):
        calls.append((material, task))
        usage["cost_usd"] += 0.01
        if "resolutions" in schema["properties"]:
            return {"resolutions": resolutions if resolutions is not None else
                    [{"id": 0, "resolved": "merged line\n", "confident": True, "rationale": "both"}]}
        return {"verdicts": verdicts if verdicts is not None else [{"id": 0, "ok": True, "reason": ""}]}
    ask.calls = calls
    return ask


def conflicted(tmp_path, text=CONFLICT, name="a.go"):
    p = tmp_path / name
    p.write_text(text)
    return str(p)


def test_parse_splits_text_and_conflicts():
    segs = resolve.parse(CONFLICT)
    assert [s[0] for s in segs] == ["text", "conflict", "text"]
    assert segs[1][1:] == ("target line\n", "base line\n", "incoming line\n")
    assert segs[0][1] == "top\n" and segs[2][1] == "bottom\n"


@pytest.mark.parametrize("text", [
    "<<<<<<< HEAD\na\n=======\nb\n>>>>>>> x\n",                 # not diff3: no base
    "<<<<<<< HEAD\na\n||||||| b\n<<<<<<< HEAD\n",                # nested
    "<<<<<<< HEAD\na\n||||||| b\nc\n=======\nd\n",               # unterminated
])
def test_parse_refuses_what_it_does_not_understand(text):
    with pytest.raises(resolve.GiveUp):
        resolve.parse(text)


def test_marker_lookalikes_outside_a_conflict_are_text():
    text = "=======\nTitle\n=======\n"
    assert resolve.parse(text) == [("text", text)]


def test_resolved_and_verified_rewrites_only_the_conflict(tmp_path):
    path = conflicted(tmp_path)
    ask = fake()
    report = resolve.run([path], "the diff", {}, ask=ask)
    assert report["resolved"] and report["verified"]
    assert open(path).read() == "top\nmerged line\nbottom\n"
    assert report["usage"]["cost_usd"] == 0.02 and len(ask.calls) == 2
    assert ask.calls[0][0] == ask.calls[1][0] and "the diff" in ask.calls[0][0]    # same bytes: cached for the check
    assert "<TARGET>\ntarget line\n</TARGET>" in ask.calls[0][0]
    assert '<resolution id="0">\nmerged line\n</resolution>' in ask.calls[1][1]


@pytest.mark.parametrize("resolutions,verdicts,why", [
    ([{"id": 0, "resolved": "x\n", "confident": False, "rationale": "needs a person"}], None, "needs a person"),
    ([], None, "no resolution"),
    ([{"id": 0, "resolved": "<<<<<<< HEAD\nx\n", "confident": True, "rationale": ""}], None, "markers"),
    (None, [{"id": 0, "ok": False, "reason": "drops the target's change"}], "drops the target's change"),
    (None, [], "no verdict"),
])
def test_any_doubt_leaves_the_file_untouched(tmp_path, resolutions, verdicts, why):
    path = conflicted(tmp_path)
    report = resolve.run([path], "", {}, ask=fake(resolutions, verdicts))
    assert not report["resolved"] and why in report["reason"]
    assert open(path).read() == CONFLICT


def test_over_the_caps_no_model_call(tmp_path, monkeypatch):
    ask = fake()
    monkeypatch.setattr(resolve, "MAX_HUNKS", 1)
    report = resolve.run([conflicted(tmp_path, CONFLICT * 2)], "", {}, ask=ask)
    assert "more than 1" in report["reason"] and not ask.calls
    monkeypatch.setattr(resolve, "MAX_CHARS", 50)
    report = resolve.run([conflicted(tmp_path)], "x" * 100, {}, ask=ask)
    assert "characters" in report["reason"] and not ask.calls


def test_a_file_without_markers_or_not_text_gives_up(tmp_path):
    ask = fake()
    assert "no conflict markers" in resolve.run([conflicted(tmp_path, "plain\n")], "", {}, ask=ask)["reason"]
    p = tmp_path / "b.bin"
    p.write_bytes(b"\xff\xfe\x00")
    assert "not text" in resolve.run([str(p)], "", {}, ask=ask)["reason"]
    assert not ask.calls


def test_missing_trailing_newline_is_restored(tmp_path):
    path = conflicted(tmp_path)
    resolve.run([path], "", {}, ask=fake([{"id": 0, "resolved": "merged line", "confident": True, "rationale": ""}]))
    assert open(path).read() == "top\nmerged line\nbottom\n"


RULES = {"low": ["e2e/**", "**/*_test.go", "**/*.md", "docs/**"], "high": ["tildaobj/**", ".github/**", "**/authz/**"]}


@pytest.mark.parametrize("paths,want", [
    (["e2e/a/b.spec.ts"], "low"),
    (["docsvc/x_test.go", "README.md"], "low"),
    (["docsvc/x.go"], "medium"),
    (["e2e/a.ts", "docsvc/x.go"], "medium"),
    (["e2e/a.ts", "tildaobj/model.go"], "high"),
    (["tildaobj/model_test.go"], "high"),
    (["svc/authz/x.md"], "high"),
    (["e2efoo/a.ts"], "medium"),
])
def test_tier(paths, want):
    assert resolve.tier(paths, RULES) == want


def test_no_rules_is_medium():
    assert resolve.tier(["e2e/a.ts"], {}) == "medium"

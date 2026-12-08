#!/usr/bin/env bash
# Tests for cherry-pick-pr/cherry-pick.sh and cherry-pick-approve/approve.sh against a local origin and a stub `gh`.
# Run: bash cherry-pick-pr/test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
fails=0
ok() { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; fails=$((fails + 1)); }
is() { [[ $2 == "$3" ]] && ok "$1" || bad "$1: got '$2', want '$3'"; }
has() { grep -qF -- "$3" "$2" && ok "$1" || bad "$1: '$3' not in $2"; }

# Stub gh: records each call's arguments and stdin; answers from $GH_PR_JSON; `pr merge` fails when $GH_MERGE_FAILS.
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG/calls"
case "$1 $2" in
  "api repos/o/r/pulls") cat >"$GH_LOG/pr.json"; printf '7\thttps://example/7\n' ;;
  "api repos/o/r/issues/7/labels") cat >"$GH_LOG/labels.json" ;;
  "api repos/o/r/pulls/7") cat "$GH_PR_JSON" ;;
  "api repos/o/r/pulls/7/reviews") cat >"$GH_LOG/review.json" ;;
  "pr merge") [[ -z ${GH_MERGE_FAILS:-} ]] ;;
  "api repos/o/r/pulls/"*|"api repos/o/r/commits/"*)          # match.sh: canned answers by path
    f="$GH_FIX/$(sed -e 's|repos/o/r/||' -e 's|?.*||' -e 's|/|_|g' <<<"$2")"
    [[ -e $f ]] || exit 1
    if [[ ${3:-} == --jq ]]; then jq -r "$4" "$f"; else cat "$f"; fi ;;
  *) echo "unexpected gh $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

# origin: `production` and `master` share a base; each case commits its own change to master.
git init -q --bare "$tmp/origin.git"
git -C "$tmp/origin.git" config uploadpack.allowFilter true
git -C "$tmp/origin.git" config uploadpack.allowAnySHA1InWant true
git init -q -b master "$tmp/w"
cd "$tmp/w"
git remote add origin "$tmp/origin.git"
seq 1 20 >a.txt; seq 1 20 >b.txt; printf '\x00\x01\x02' >bin.dat; echo gone >old.txt
git add . && git commit -qm base
git branch production
# production drifts: far from line 10 in a.txt, two lines from line 10 in b.txt
git checkout -q production
sed -i.bak 's/^2$/two/' a.txt && sed -i.bak 's/^12$/twelve/' b.txt && rm ./*.bak
git commit -qam "production only"
git checkout -q master
git push -q origin master production

pick() { # <case> -> runs cherry-pick.sh for master's tip, outputs in $tmp/<case>.out
  git push -q origin master
  export GH_LOG="$tmp/$1"; mkdir -p "$GH_LOG"
  GITHUB_OUTPUT="$tmp/$1.out" GH_TOKEN=x REPO=o/r TARGET=production SHA=$(git rev-parse HEAD) PR_NUMBER=5 \
    PICK_BRANCH="cherry-pick-$1" AUTHOR='Dev <dev@x>' COMMITTER='Bot <bot@x>' BODY='[x] cleanup branches' \
    LABELS=$'cherry-pick\nautomerge' PR_TITLE="t" PR_LABELS='["bug","production","cherry-pick-identical"]' \
    ORIGIN_URL="file://$tmp/origin.git" RUNNER_TEMP="$tmp" ${PICK_ENV:+env $PICK_ENV} bash "$here/cherry-pick-pr/cherry-pick.sh" >"$tmp/$1.log" 2>&1 ||
    { bad "$1: cherry-pick.sh failed"; cat "$tmp/$1.log"; }
}
val() { sed -n "s/^$2=//p" "$tmp/$1.out"; }

# 1. identical: a text edit, a binary edit, a new file and a delete, as a squash commit
sed -i.bak 's/^10$/ten/' a.txt && rm a.txt.bak
printf '\x00\x09\x02' >bin.dat; echo new >new.txt; git rm -q old.txt
git add . && git commit -qm "pr 5"
pick identical
is "identical: result" "$(val identical result)" clean
is "identical: identical" "$(val identical identical)" true
is "identical: head sha is the pushed commit" "$(val identical head_sha)" "$(git -C "$tmp/origin.git" rev-parse cherry-pick-identical)"
is "identical: labels" "$(jq -c .labels "$GH_LOG/labels.json")" '["cherry-pick","automerge","bug","cherry-pick-identical"]'
has "identical: body" "$GH_LOG/pr.json" "identical to the original change"
is "identical: production's own change kept" "$(git -C "$tmp/origin.git" show cherry-pick-identical:a.txt | sed -n 2p)" two

# 2. clean, but the lines around the change differ on production (a merge commit this time)
git checkout -q -b feat
sed -i.bak 's/^10$/TEN/' b.txt && rm b.txt.bak && git commit -qam "edit b"
git checkout -q master && git merge -q --no-ff -m "pr 6" feat && git branch -qD feat
pick context
is "context: result" "$(val context result)" clean
is "context: identical" "$(val context identical)" false
is "context: labels" "$(jq -c .labels "$GH_LOG/labels.json")" '["cherry-pick","automerge","bug"]'
has "context: body" "$GH_LOG/pr.json" "surrounding code differs"

# 3. conflict: master rewrites the line production changed; the source side wins and the PR says so
sed -i.bak 's/^2$/TWO/' a.txt && rm a.txt.bak && git commit -qam "pr 7"
pick conflict
is "conflict: result" "$(val conflict result)" conflict
is "conflict: identical" "$(val conflict identical)" false
is "conflict: labels" "$(jq -c .labels "$GH_LOG/labels.json")" '["cherry-pick","automerge","bug","cherry-pick-conflict"]'
has "conflict: body names the file" "$GH_LOG/pr.json" '- `a.txt`'
is "conflict: source side taken" "$(git -C "$tmp/origin.git" show cherry-pick-conflict:a.txt | sed -n 2p)" TWO

# 4. the same conflict with the resolver on: a stub model keeps both sides, and a second stub call approves
cat >"$tmp/bin/fake-claude" <<'STUB'
#!/usr/bin/env bash
in=$(cat); echo "$in" >>"$CLAUDE_LOG"
if [[ $in == *"Check each proposed resolution"* ]]; then
  echo "{\"total_cost_usd\":0.02,\"structured_output\":{\"verdicts\":[{\"id\":0,\"ok\":${FAKE_OK:-true},\"reason\":\"loses two\"}]}}"
else
  echo '{"total_cost_usd":0.03,"structured_output":{"resolutions":[{"id":0,"resolved":"two and TWO\n","confident":true,"rationale":"keeps both edits"}]}}'
fi
STUB
chmod +x "$tmp/bin/fake-claude"
mkdir -p .github && echo '{"low": ["a.txt"], "high": ["b.txt"]}' >.github/cherry-pick-risk.json
git add .github && git commit -qm rules && git push -q origin master:production-rules
git -C "$tmp/origin.git" update-ref refs/heads/production "$(git -C "$tmp/origin.git" commit-tree -p production -m rules \
  "$(git -C "$tmp/origin.git" rev-parse production^{tree})")"   # production keeps its tree; rules are read from it below
git checkout -q HEAD~1 -- . 2>/dev/null; git reset -q --hard HEAD~1
export CLAUDE_LOG="$tmp/claude.log"
PICK_ENV="RESOLVE=true RESOLVE_LLM_CMD=fake-claude RISK_RULES=missing.json" pick resolved
is "resolved: result" "$(val resolved result)" resolved
is "resolved: verified, tier (no rules file: medium), cost" "$(val resolved verified)/$(val resolved tier)/$(val resolved cost_usd)" true/medium/0.05
is "resolved: conflicts output" "$(val resolved conflicts)" '["a.txt"]'
is "resolved: labels" "$(jq -c .labels "$GH_LOG/labels.json")" '["cherry-pick","automerge","bug","cherry-pick-resolved"]'
has "resolved: body gives the rationale" "$GH_LOG/pr.json" '- `a.txt`: keeps both edits'
is "resolved: the model's lines are what was pushed" "$(git -C "$tmp/origin.git" show cherry-pick-resolved:a.txt | sed -n 2p)" "two and TWO"
is "resolved: nothing else in the file changed" "$(git -C "$tmp/origin.git" diff --stat production cherry-pick-resolved | tail -1 | tr -s ' ')" " 1 file changed, 1 insertion(+), 1 deletion(-)"
is "resolved: one commit on production" "$(git -C "$tmp/origin.git" rev-list --count production..cherry-pick-resolved)" 1
has "resolved: the model saw the three sides" "$CLAUDE_LOG" "<TARGET>"

# 5. the check says no: back to the source side winning, and the PR says why
PICK_ENV="RESOLVE=true RESOLVE_LLM_CMD=fake-claude FAKE_OK=false" pick rejected
is "rejected: result" "$(val rejected result)/$(val rejected verified)" conflict/false
is "rejected: source side taken" "$(git -C "$tmp/origin.git" show cherry-pick-rejected:a.txt | sed -n 2p)" TWO
has "rejected: body says why" "$GH_LOG/pr.json" "Not resolved automatically: check rejected a.txt: loses two"
is "rejected: labels" "$(jq -c .labels "$GH_LOG/labels.json")" '["cherry-pick","automerge","bug","cherry-pick-conflict"]'

# 6. risk tier is read from the target branch's rules file
git -C "$tmp/origin.git" update-ref refs/heads/production "$(git -C "$tmp/origin.git" commit-tree -p production -m rules \
  "$(cd "$tmp/origin.git" && GIT_INDEX_FILE="$tmp/idx" git read-tree production && \
     GIT_INDEX_FILE="$tmp/idx" git update-index --add --cacheinfo 100644,"$(git rev-parse production-rules:.github/cherry-pick-risk.json)",.github/cherry-pick-risk.json && \
     GIT_INDEX_FILE="$tmp/idx" git write-tree)")"
PICK_ENV="RESOLVE=true RESOLVE_LLM_CMD=fake-claude" pick tiered
is "tiered: low from the target's rules" "$(val tiered result)/$(val tiered tier)" resolved/low

# match.sh: a cherry-pick opened by hand, compared with the merged PR it names
export GH_FIX="$tmp/fix"; mkdir -p "$GH_FIX"
orig=$(git rev-parse HEAD~1)     # "pr 6": the merge commit that edits b.txt, clean but not identical on production
first=$(git rev-parse HEAD~2)    # "pr 5": identical on production
git checkout -q -b manual origin/production 2>/dev/null || git checkout -q -b manual production
git fetch -q origin production && git reset -q --hard FETCH_HEAD
git cherry-pick -x "$first" >/dev/null && git push -q origin manual
mhead=$(git rev-parse HEAD)
git checkout -q master
fix() { cat >"$GH_FIX/$1"; }
jq -n --arg h "$mhead" '{state: "open", draft: false, title: "pr 5 again", body: "picks #5 and mentions #6 and #999", commits: 1,
  base: {ref: "production"}, head: {sha: $h, ref: "manual", repo: {full_name: "o/r"}}, user: {login: "dev"}}' | fix pulls_8
jq -n --arg m "(cherry picked from commit $first)" '[{commit: {message: ("pr 5\n\n" + $m)}, parents: [{}]}]' | fix pulls_8_commits
echo '[{"number": 5}]' | fix "commits_${first}_pulls"
jq -n --arg s "$first" '{merged: true, base: {ref: "master"}, merge_commit_sha: $s}' | fix pulls_5
jq -n --arg s "$orig" '{merged: true, base: {ref: "master"}, merge_commit_sha: $s}' | fix pulls_6
match() { # <case> [VAR=value...]
  local c=$1; shift
  env GITHUB_OUTPUT="$tmp/$c.out" GH_TOKEN=x REPO=o/r PR=8 SOURCE=master TARGET=production RUNNER_TEMP="$tmp" \
    ORIGIN_URL="file://$tmp/origin.git" "$@" bash "$here/cherry-pick-approve/match.sh" >"$tmp/$c.log" 2>&1 || bad "$c: match.sh failed: $(tail -2 "$tmp/$c.log")"
}
match m-ok
is "match: identical to #5" "$(val m-ok identical)/$(val m-ok original)/$(val m-ok head_sha)" "true/5/$mhead"
jq '.merged = false' "$GH_FIX/pulls_5" | fix pulls_5.tmp && mv "$GH_FIX/pulls_5.tmp" "$GH_FIX/pulls_5"
match m-unmerged
is "match: the original was never merged" "$(val m-unmerged identical)" false
jq '.merged = true | .base.ref = "feature"' "$GH_FIX/pulls_5" | fix pulls_5.tmp && mv "$GH_FIX/pulls_5.tmp" "$GH_FIX/pulls_5"
match m-elsewhere
is "match: merged, but not into the source branch" "$(val m-elsewhere identical)" false
jq '.merged = true | .base.ref = "master"' "$GH_FIX/pulls_5" | fix pulls_5.tmp && mv "$GH_FIX/pulls_5.tmp" "$GH_FIX/pulls_5"
git checkout -q manual && echo extra >>new.txt && git commit -qam "and one more thing" && git push -q origin manual
jq --arg h "$(git rev-parse HEAD)" '.head.sha = $h | .commits = 2' "$GH_FIX/pulls_8" | fix pulls_8.tmp && mv "$GH_FIX/pulls_8.tmp" "$GH_FIX/pulls_8"
jq '. + [{commit: {message: "and one more thing"}, parents: [{}]}]' "$GH_FIX/pulls_8_commits" | fix c.tmp && mv "$GH_FIX/c.tmp" "$GH_FIX/pulls_8_commits"
git checkout -q master
match m-extra
is "match: an extra commit on top is not identical" "$(val m-extra identical)" false
jq '.title = "unrelated" | .body = null' "$GH_FIX/pulls_8" | fix pulls_8.tmp && mv "$GH_FIX/pulls_8.tmp" "$GH_FIX/pulls_8"
echo '[{"commit": {"message": "x"}, "parents": [{}]}, {"commit": {"message": "y"}, "parents": [{}]}]' | fix pulls_8_commits
match m-none
is "match: names no pull request" "$(val m-none identical)" false
has "match: says so" "$tmp/m-none.log" "names no pull request"

# approve.sh
sha=abc123
pr_json() { jq -n --arg s "${1:-open}" --arg b "${2:-production}" --arg h "${3:-$sha}" --arg u "${4:-tilda-gitbot[bot]}" --argjson c "${5:-1}" \
  '{state: $s, draft: false, base: {ref: $b}, head: {sha: $h, repo: {full_name: "o/r"}}, user: {login: $u}, commits: $c}' >"$tmp/prj"; }
approve() { # <case> [VAR=value...] -> exit code; status in $tmp/<case>.out
  export GH_LOG="$tmp/$1" GH_PR_JSON="$tmp/prj"; mkdir -p "$GH_LOG"; : >"$GH_LOG/calls"; local c=$1; shift; rm -f "$tmp/$c.out"
  env GITHUB_OUTPUT="$tmp/$c.out" GH_TOKEN=x REPO=o/r TARGET=production PR=7 HEAD_SHA=$sha IDENTICAL=true \
    AUTHOR='tilda-gitbot[bot]' METHOD=squash "$@" bash "$here/cherry-pick-approve/approve.sh" >"$tmp/$c.log" 2>&1
}

pr_json; approve a-ok && rc=0 || rc=$?
is "approve: succeeds" "$rc" 0
is "approve: status" "$(val a-ok status)" merging
is "approve: review pinned to the commit" "$(jq -c '[.event, .commit_id]' "$GH_LOG/review.json")" '["APPROVE","abc123"]'
has "approve: auto-merge" "$GH_LOG/calls" "pr merge 7 --repo o/r --auto --squash --match-head-commit abc123"

pr_json; approve a-not IDENTICAL=false && rc=0 || rc=$?
is "not identical: status" "$rc/$(val a-not status)" 0/skipped
is "not identical: GitHub not called" "$(wc -l <"$GH_LOG/calls" | tr -d ' ')" 0

pr_json; approve a-low IDENTICAL=false RESULT=resolved VERIFIED=true TIER=low && rc=0 || rc=$?
is "resolved, checked, low risk: approved" "$rc/$(val a-low status)" 0/merging
has "resolved: the review says why" "$GH_LOG/review.json" "low-risk files"
for v in "RESULT=resolved VERIFIED=true TIER=medium" "RESULT=resolved VERIFIED=false TIER=low" "RESULT=conflict VERIFIED=true TIER=low" "RESULT=resolved VERIFIED=true TIER="; do
  pr_json; approve a-nolow IDENTICAL=false $v && rc=0 || rc=$?
  is "not approved ($v)" "$rc/$(val a-nolow status)/$(wc -l <"$GH_LOG/calls" | tr -d ' ')" 0/skipped/0
done

pr_json open production "" dev 3; approve a-manual AUTHOR= ORIGINAL=5 && rc=0 || rc=$?
is "opened by hand, several commits, no author pinned: approved" "$rc/$(val a-manual status)" 0/merging
has "by hand: the review names the original" "$GH_LOG/review.json" "(#5)"

pr_json; approve a-dry DRY_RUN=true && rc=0 || rc=$?
is "dry run: status" "$rc/$(val a-dry status)" 0/dry-run
[[ ! -e $GH_LOG/review.json ]] && ok "dry run: no review" || bad "dry run: reviewed"

pr_json; approve a-nomerge GH_MERGE_FAILS=1 && rc=0 || rc=$?
is "auto-merge unavailable: approved, not failed" "$rc/$(val a-nomerge status)" 0/approved

for c in "closed::::" ":master:::" "::other::" ":::someone:" "::::2"; do
  IFS=: read -r s b h u n <<<"$c"
  pr_json "$s" "$b" "$h" "$u" "$n"; approve "a-guard" && rc=0 || rc=$?
  [[ $rc != 0 && ! -e $GH_LOG/review.json ]] && ok "guard ($c): refused" || bad "guard ($c): rc=$rc"
done

echo; [[ $fails == 0 ]] && echo "all passed" || { echo "$fails failed"; exit 1; }

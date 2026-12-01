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
    ORIGIN_URL="file://$tmp/origin.git" RUNNER_TEMP="$tmp" bash "$here/cherry-pick-pr/cherry-pick.sh" >"$tmp/$1.log" 2>&1 ||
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

# approve.sh
sha=abc123
pr_json() { jq -n --arg s "${1:-open}" --arg b "${2:-production}" --arg h "${3:-$sha}" --arg u "${4:-tilda-gitbot[bot]}" --argjson c "${5:-1}" \
  '{state: $s, base: {ref: $b}, head: {sha: $h, repo: {full_name: "o/r"}}, user: {login: $u}, commits: $c}' >"$tmp/prj"; }
approve() { # <case> [VAR=value...] -> exit code; status in $tmp/<case>.out
  export GH_LOG="$tmp/$1" GH_PR_JSON="$tmp/prj"; mkdir -p "$GH_LOG"; : >"$GH_LOG/calls"; local c=$1; shift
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

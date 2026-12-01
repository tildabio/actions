#!/usr/bin/env bash
# Cherry-pick a merged pull request's merge commit onto TARGET in a new branch, push it and open a pull request,
# as carloscastrojumo/github-cherry-pick-action@v1.0.9 did (same branch, commit, title, body and labels), but
# fetching only the commits involved: the merge commit with its parents and the target's tip. The old way, a
# full-history checkout plus `git fetch --all` of every branch, took up to ~2 minutes in tildabio/main.
set -euo pipefail
: "${GH_TOKEN:?}" "${REPO:?}" "${TARGET:?}" "${SHA:?}" "${PR_NUMBER:?}" "${AUTHOR:?}" "${COMMITTER:?}"

# "Display Name <email>", as the old action parsed it.
parse() {
  [[ $1 =~ ^([^<]+)\<([^>]+)\>$ ]] || { echo "::error::'$1' is not 'Display Name <email>'"; exit 1; }
  local name email
  name=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"${BASH_REMATCH[1]}")
  email=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"${BASH_REMATCH[2]}")
  [[ -n $name && -n $email ]] || { echo "::error::'$1' has an empty name or email"; exit 1; }
  printf '%s\n%s\n' "$name" "$email"
}
{ read -r author_name; read -r _; } < <(parse "$AUTHOR")
{ read -r _; read -r committer_email; } < <(parse "$COMMITTER")

branch=${PICK_BRANCH:-cherry-pick-$TARGET-$SHA}
dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/cherry-pick.XXXXXX")
trap 'rm -rf "$dir" "$dir".*' EXIT
git init -q "$dir"
cd "$dir"
git remote add origin "${ORIGIN_URL:-https://x-access-token:${GH_TOKEN}@github.com/${REPO}.git}"
# As the old action did: user.name is the author's name and user.email the committer's email (the cherry-pick
# keeps the original commit's author, so this names the committer). In this repository, not ~/.gitconfig,
# which other jobs on a self-hosted runner share.
git config user.name "$author_name"
git config user.email "$committer_email"

echo "::group::Fetch ${SHA} and ${TARGET}"
# Commits and trees only (blobs are fetched when something reads them): the merge commit and its parents, which
# is all `cherry-pick -m 1` reads, and the target's tip. A full snapshot of a big repository is hundreds of MB.
git config remote.origin.promisor true
git config remote.origin.partialclonefilter blob:none
git fetch -q --no-tags --filter=blob:none --depth=2 origin "$SHA"
git fetch -q --no-tags --filter=blob:none --depth=1 origin "+refs/heads/${TARGET}:refs/remotes/origin/${TARGET}"
echo "::endgroup::"

echo "::group::Cherry-pick onto ${branch}"
# Check out only the files the pull request changed: the cherry-pick's result is the same whole tree (every
# other path keeps the target's version), but only those files' contents are downloaded.
# Each path as a literal, anchored pattern (no-cone patterns are gitignore syntax).
git -c core.quotePath=false diff --name-only --no-renames "${SHA}^1" "$SHA" |
  sed -e 's/[][*?\\]/\\&/g' -e 's|^|/|' >"$dir.paths"
git sparse-checkout set --no-cone --stdin <"$dir.paths"
git checkout -q -b "$branch" "origin/${TARGET}"
# A plain pick first, only to learn whether the change applies as it was written. A conflict is still resolved
# as before (the source side wins), but is now named on the pull request instead of passing unseen.
# With RESOLVE=true a content conflict goes to resolve.py first (two model calls, bounded); whatever it will not
# vouch for falls back to the source-side pick, so the worst case is today's behaviour.
resolve() {
  local files=() f
  while IFS= read -r f; do files+=("$f"); done <<<"$conflicts"
  # both-modified text conflicts only: a delete, a rename or an add on one side is a person's call
  [[ -n $conflicts && -z $(git status --porcelain | grep -E '^(DD|AU|UD|UA|DU|AA) ' || true) ]] || return 1
  git diff --no-renames "${SHA}^1" "$SHA" -- "${files[@]}" >"$dir.diff"
  git show "origin/${TARGET}:${RISK_RULES:-.github/cherry-pick-risk.json}" >"$dir.rules" 2>/dev/null || echo '{}' >"$dir.rules"
  RESOLVE_REF="${REPO}#${PR_NUMBER}" "${PYTHON:-python3}" "$(dirname "$0")/resolve.py" \
    --diff "$dir.diff" --rules "$dir.rules" --report "$dir.report" -- "${files[@]}" || return 1
  git add -- "${files[@]}" && git -c core.editor=true cherry-pick --continue
}
result=clean
conflicts=""
if ! git -c merge.conflictStyle=diff3 cherry-pick -m 1 "$SHA"; then
  result=conflict
  conflicts=$(git -c core.quotePath=false diff --name-only --diff-filter=U)
  if [[ ${RESOLVE:-} == true ]] && resolve; then
    result=resolved
  else
    git cherry-pick --abort 2>/dev/null || git reset -q --hard "origin/${TARGET}"
    git cherry-pick -m 1 --strategy=recursive --strategy-option=theirs "$SHA"
  fi
fi
report() { [[ -s $dir.report ]] && jq -r "$1" "$dir.report" || true; }
tier=$(report .tier); verified=$(report .verified); cost=$(report .usage.cost_usd); gave_up=$(report .reason)
# Identical: the picked commit is the same patch as the merged PR, context lines included (line numbers and
# whitespace aside). A clean pick whose surroundings differ on the target is not identical.
patch_id() { git diff --no-renames --binary "$1" "$2" | git patch-id --stable | cut -d' ' -f1; }
identical=false
if [[ $result == clean ]]; then
  want=$(patch_id "${SHA}^1" "$SHA")
  [[ -n $want && $want == "$(patch_id "origin/${TARGET}" HEAD)" ]] && identical=true
fi
head_sha=$(git rev-parse HEAD)
echo "result=${result} identical=${identical}"
if [[ ${FORCE:-} == true ]]; then
  git push -q -u origin "$branch" --force
else
  git push -q -u origin "$branch"
fi
echo "::endgroup::"

echo "::group::Open the pull request"
title=${TITLE:-$PR_TITLE}
if [[ -n ${BODY:-} ]]; then
  body=${BODY/\{old_pull_request_id\}/$PR_NUMBER}
else
  body=${PR_BODY:-}
fi
if [[ $identical == true ]]; then
  note="Cherry-pick of #${PR_NUMBER} (${SHA}) onto \`${TARGET}\`: identical to the original change."
elif [[ $result == clean ]]; then
  note="Cherry-pick of #${PR_NUMBER} (${SHA}) onto \`${TARGET}\`: applied without conflict, but the surrounding code differs on \`${TARGET}\`. Review the diff."
elif [[ $result == resolved ]]; then
  note="Cherry-pick of #${PR_NUMBER} (${SHA}) onto \`${TARGET}\`: **conflicts resolved automatically** and checked by a second pass (risk tier: ${tier}). Only the conflicting lines were written; review them:"$'\n'"$(report '.hunks[] | "- `\(.path)`: \(.rationale)"')"
else
  note="Cherry-pick of #${PR_NUMBER} (${SHA}) onto \`${TARGET}\`: **conflicts**, resolved by taking the incoming side. Check that nothing \`${TARGET}\` needs was overwritten${conflicts:+ in:$'\n'$(sed 's/.*/- `&`/' <<<"$conflicts")}"
  [[ -z $gave_up ]] || note+=$'\n\n'"Not resolved automatically: ${gave_up}"
fi
body="${body:+$body$'\n\n'}${note}"
pr=$(jq -n --arg head "$branch" --arg base "$TARGET" --arg title "$title" --arg body "$body" \
       '{head: $head, base: $base, title: $title} + (if $body == "" then {} else {body: $body} end)' |
     gh api "repos/${REPO}/pulls" --input - --jq '[.number, .html_url] | @tsv')
number=${pr%%$'\t'*}
url=${pr#*$'\t'}
echo "opened ${url}"

# The labels asked for, plus the merged PR's own (but not one named after the target branch).
labels=$(jq -cn --arg asked "${LABELS:-}" --argjson inherited "${PR_LABELS:-[]}" --arg target "$TARGET" '
  [($asked | split("[\n,]+"; null)[] | gsub("^\\s+|\\s+$"; "") | select(. != "")),
   ($inherited[] | select(. != $target and (startswith("cherry-pick-") | not)))]')
[[ $identical == true ]] && labels=$(jq -c '. + ["cherry-pick-identical"]' <<<"$labels")
[[ $result == conflict ]] && labels=$(jq -c '. + ["cherry-pick-conflict"]' <<<"$labels")
[[ $result == resolved ]] && labels=$(jq -c '. + ["cherry-pick-resolved"]' <<<"$labels")
if [[ $labels != "[]" ]]; then
  jq -n --argjson labels "$labels" '{labels: $labels}' |
    gh api "repos/${REPO}/issues/${number}/labels" --input - --silent
fi
echo "::endgroup::"

{
  echo "number=${number}"
  echo "html_url=${url}"
  echo "head_sha=${head_sha}"
  echo "result=${result}"
  echo "identical=${identical}"
  echo "tier=${tier}"
  echo "verified=${verified}"
  echo "cost_usd=${cost}"
  echo "conflicts=$(jq -cRn --arg c "$conflicts" '$c | split("\n") | map(select(. != ""))')"
} >>"${GITHUB_OUTPUT:-/dev/null}"

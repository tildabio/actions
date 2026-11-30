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
trap 'rm -rf "$dir" "$dir.paths"' EXIT
git init -q "$dir"
cd "$dir"
git remote add origin "https://x-access-token:${GH_TOKEN}@github.com/${REPO}.git"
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
git cherry-pick -m 1 --strategy=recursive --strategy-option=theirs "$SHA"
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
pr=$(jq -n --arg head "$branch" --arg base "$TARGET" --arg title "$title" --arg body "$body" \
       '{head: $head, base: $base, title: $title} + (if $body == "" then {} else {body: $body} end)' |
     gh api "repos/${REPO}/pulls" --input - --jq '[.number, .html_url] | @tsv')
number=${pr%%$'\t'*}
url=${pr#*$'\t'}
echo "opened ${url}"

# The labels asked for, plus the merged PR's own (but not one named after the target branch).
labels=$(jq -cn --arg asked "${LABELS:-}" --argjson inherited "${PR_LABELS:-[]}" --arg target "$TARGET" '
  [($asked | split("[\n,]+"; null)[] | gsub("^\\s+|\\s+$"; "") | select(. != "")),
   ($inherited[] | select(. != $target))]')
if [[ $labels != "[]" ]]; then
  jq -n --argjson labels "$labels" '{labels: $labels}' |
    gh api "repos/${REPO}/issues/${number}/labels" --input - --silent
fi
echo "::endgroup::"

{
  echo "number=${number}"
  echo "html_url=${url}"
} >>"${GITHUB_OUTPUT:-/dev/null}"

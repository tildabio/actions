#!/usr/bin/env bash
# Is this pull request, opened by hand, the same patch as a merged pull request it names? Candidates come from the PR
# itself (#N in its title, body or branch name; "cherry picked from commit <sha>" in its commits) and each must be
# a PR merged into SOURCE. Identical means the same `git patch-id` (context included), as in cherry-pick-pr.
# Nothing from the pull request is executed: its commits are only diffed.
set -euo pipefail
: "${GH_TOKEN:?}" "${REPO:?}" "${PR:?}" "${SOURCE:?}" "${TARGET:?}"
out() { echo "$1" >>"${GITHUB_OUTPUT:-/dev/null}"; }
no() { echo "$1"; out "identical=false"; exit 0; }

pr=$(gh api "repos/${REPO}/pulls/${PR}")
head=$(jq -r .head.sha <<<"$pr")
n=$(jq -r .commits <<<"$pr")
out "head_sha=${head}"
[[ $(jq -r .base.ref <<<"$pr") == "$TARGET" ]] || no "not a pull request into ${TARGET}"
[[ $(jq -r .head.repo.full_name <<<"$pr") == "$REPO" ]] || no "from a fork"
[[ $n -le 20 ]] || no "${n} commits: not compared"

commits=$(gh api "repos/${REPO}/pulls/${PR}/commits?per_page=100")
[[ $(jq '[.[] | select(.parents | length > 1)] | length' <<<"$commits") == 0 ]] || no "has a merge commit: not compared"
# merged PRs it could be a pick of: numbers it names, and the PRs of commits it says it was picked from
numbers=$(jq -r '[.title, .body // "", .head.ref] | join(" ")' <<<"$pr" | grep -oE '#[0-9]+|cherry-pick-[0-9]+' | grep -oE '[0-9]+' || true)
for sha in $(jq -r '.[].commit.message' <<<"$commits" | sed -nE 's/.*cherry picked from commit ([0-9a-f]{7,40}).*/\1/p'); do
  numbers+=$'\n'$(gh api "repos/${REPO}/commits/${sha}/pulls" --jq '.[].number' 2>/dev/null || true)
done
numbers=$(sort -un <<<"$numbers" | grep -vx "$PR" | head -8 || true)
[[ -n $numbers ]] || no "names no pull request it could be a cherry-pick of"

dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/cherry-pick-match.XXXXXX")
trap 'rm -rf "$dir"' EXIT
git init -q "$dir"
cd "$dir"
git remote add origin "${ORIGIN_URL:-https://x-access-token:${GH_TOKEN}@github.com/${REPO}.git}"
git config remote.origin.promisor true
git config remote.origin.partialclonefilter blob:none
patch_id() { git diff --no-renames --binary "$1" "$2" | git patch-id --stable | cut -d' ' -f1; }

git fetch -q --no-tags --filter=blob:none --depth=$((n + 1)) origin "$head"
[[ $(git rev-list --count "${head}~${n}..${head}") == "$n" ]] || no "history is not a straight line"
mine=$(patch_id "${head}~${n}" "$head")
[[ -n $mine ]] || no "changes nothing"

for number in $numbers; do
  orig=$(gh api "repos/${REPO}/pulls/${number}" 2>/dev/null) || continue
  [[ $(jq -r '.merged' <<<"$orig") == true && $(jq -r .base.ref <<<"$orig") == "$SOURCE" ]] || continue
  sha=$(jq -r .merge_commit_sha <<<"$orig")
  git fetch -q --no-tags --filter=blob:none --depth=2 origin "$sha" || continue
  if [[ $(patch_id "${sha}^1" "$sha") == "$mine" ]]; then
    echo "same patch as #${number} (${sha}), merged into ${SOURCE}"
    out "identical=true"
    out "original=${number}"
    exit 0
  fi
  echo "#${number}: merged into ${SOURCE}, but not the same patch"
done
no "not the same patch as any merged pull request it names"

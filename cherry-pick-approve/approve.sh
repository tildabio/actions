#!/usr/bin/env bash
# Approve a cherry-pick pull request that cherry-pick-pr found identical to the PR it was picked from, and set it to
# merge once its required checks pass. Anything unexpected about the PR is an error, not an approval.
set -euo pipefail
: "${GH_TOKEN:?}" "${REPO:?}" "${TARGET:?}"
out() { echo "status=$1" >>"${GITHUB_OUTPUT:-/dev/null}"; echo "status: $1"; }

if [[ ${IDENTICAL:-} == true ]]; then
  why="this cherry-pick is the same patch as the pull request it was picked from${ORIGINAL:+ (#${ORIGINAL})}"
elif [[ ${RESULT:-} == resolved && ${VERIFIED:-} == true && ${TIER:-} == low ]]; then
  why="its conflicts are only in low-risk files, and their resolution passed a second, independent check"
else
  why=""
fi
if [[ -z $why || -z ${PR:-} || -z ${HEAD_SHA:-} ]]; then
  echo "Not identical, and not a checked low-risk resolution: left for a person."
  out skipped
  exit 0
fi

# The PR as it is now, not as the earlier job left it.
pr=$(gh api "repos/${REPO}/pulls/${PR}")
check() { # <what> <actual> <expected>
  [[ $2 == "$3" ]] || { echo "::error::cherry-pick PR #${PR}: $1 is '$2', expected '$3'. Not approving."; exit 1; }
}
check state "$(jq -r .state <<<"$pr")" open
check base "$(jq -r .base.ref <<<"$pr")" "$TARGET"
check "head commit" "$(jq -r .head.sha <<<"$pr")" "$HEAD_SHA"
check "head repository" "$(jq -r .head.repo.full_name <<<"$pr")" "$REPO"
check draft "$(jq -r .draft <<<"$pr")" false
if [[ -n ${AUTHOR:-} ]]; then
  check author "$(jq -r .user.login <<<"$pr")" "$AUTHOR"
  check "commit count" "$(jq -r .commits <<<"$pr")" 1
fi

if [[ ${DRY_RUN:-} == true ]]; then
  echo "Dry run: would approve #${PR} at ${HEAD_SHA}${METHOD:+ and enable auto-merge (${METHOD})}."
  out dry-run
  exit 0
fi

# commit_id pins the approval to the commit that was compared.
jq -n --arg sha "$HEAD_SHA" --arg why "$why" \
  '{event: "APPROVE", commit_id: $sha,
    body: "Approved automatically: \($why). It merges when its required checks pass."}' |
  gh api "repos/${REPO}/pulls/${PR}/reviews" --input - --silent
echo "approved #${PR}"

if [[ -z ${METHOD:-} ]]; then
  out approved
elif gh pr merge "$PR" --repo "$REPO" --auto "--${METHOD}" --match-head-commit "$HEAD_SHA"; then
  out merging
else
  echo "::warning::approved #${PR}, but auto-merge could not be enabled; it needs merging by hand."
  out approved
fi

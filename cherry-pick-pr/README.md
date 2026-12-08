# Cherry Pick PR Action

A reusable GitHub Action that automatically cherry-picks merged PRs to a target branch based on a decision pattern in the PR body.

## Features

- ✅ Automatic cherry-pick based on PR body decision
- ✅ Works with any branch names (master/main/production/staging/develop)
- ✅ Reads the decision exactly like the validate-merge-decision check (shared parser)
- ✅ Customizable labels and PR body
- ✅ Safe validation before cherry-picking
- ✅ Works across any repository

## Usage

### Basic Example

```yaml
name: Cherry Pick to Production

on:
  pull_request:
    types: [closed]
    branches: [master]

jobs:
  cherry-pick:
    name: Cherry pick to production
    runs-on: ubuntu-latest
    if: github.event.pull_request.merged == true

    steps:
      - name: Cherry pick to production branch
        uses: tildabio/actions/cherry-pick-pr@main
        with:
          source-branch: 'master'
          target-branch: 'production'
          github-token: ${{ secrets.GH_PAT }}
          pr-body: ${{ github.event.pull_request.body }}
```

### Advanced Example with Custom Configuration

```yaml
- name: Cherry pick to staging
  uses: tildabio/actions/cherry-pick-pr@main
  with:
    source-branch: 'develop'
    target-branch: 'staging'
    github-token: ${{ secrets.GH_PAT }}
    pr-body: ${{ github.event.pull_request.body }}
    cherry-pick-branch-prefix: 'auto-merge-'
    cherry-pick-pr-body: |
      Automated cherry-pick from develop to staging
      [x] cleanup branches
    labels: |
      cherry-pick
      automated
      staging
```

## Inputs

| Input | Description | Required | Default |
|-------|-------------|----------|---------|
| `source-branch` | Branch where PR was merged (e.g., master, main, develop) | Yes | - |
| `target-branch` | Branch to cherry-pick into (e.g., production, staging) | Yes | - |
| `github-token` | GitHub token for API operations (use `secrets.GH_PAT` or `secrets.GITHUB_TOKEN`) | Yes | - |
| `pr-body` | The PR body text to check for merge decision | Yes | - |
| `cherry-pick-branch-prefix` | Prefix for the cherry-pick branch name | No | `cherry-pick-` |
| `cherry-pick-pr-body` | Body text for the created cherry-pick PR | No | `[x] cleanup branches` |
| `labels` | Labels to add to cherry-pick PR (newline or comma separated) | No | `cherry-pick`<br>`automerge` |
| `decision-branch` | The branch the decision line must name, when `target-branch` stands in for it (a sandbox) | No | `target-branch` |
| `decision-pattern` | Custom regex pattern to search in PR body | No | Auto-generated |
| `resolve-conflicts` | `true`: a model resolves content conflicts (see below) | No | `false` |
| `anthropic-api-key`, `anthropic-base-url` | Key, and gateway URL if any, for `resolve-conflicts` | No | - |
| `risk-rules` | Path of the risk-tier JSON on the target branch | No | `.github/cherry-pick-risk.json` |

## Outputs

| Output | Description |
|--------|-------------|
| `should-cherry-pick` | Whether the cherry-pick should proceed (`true`/`false`) |
| `cherry-pick-status` | Status of the operation (`success`/`skipped`/`failed`) |
| `pr-number`, `pr-url` | The cherry-pick pull request |
| `head-sha` | The cherry-pick commit that was pushed |
| `result` | `clean`, `resolved` or `conflict` (see How It Works) |
| `tier`, `verified`, `cost-usd` | Set when `resolve-conflicts` ran: risk tier of the conflicted files, whether the check passed, model spend |
| `identical` | `true` when the picked commit is the same patch as the merged PR |

## How It Works

1. **Decision Check**: the PR body is read by [`merge-decision/decision.py`](../merge-decision), the same parser the
   `validate-merge-decision` check uses, so a description that passes the check is exactly what this action acts on.
   Only an unambiguous `Merge this PR into branch {target-branch}: Yes` cherry-picks; formatting (bold, bullets,
   spacing, case, punctuation, commentary after the answer) does not matter. See [its README](../merge-decision/README.md)
   for every accepted and rejected form.

2. **Cherry Pick**: If approved, creates a new PR with the changes cherry-picked to the target branch

3. **Classify**: the pull request says how the pick went, in its description and with a label:

   | Outcome | Meaning | Label |
   |---------|---------|-------|
   | identical | Same patch as the merged PR, context lines included (`git patch-id`) | `cherry-pick-identical` |
   | clean | Applied without conflict, but the surrounding code differs on the target | none |
   | resolved | Conflicts resolved by a model and passed a second check (`resolve-conflicts`) | `cherry-pick-resolved` |
   | conflict | Conflicting hunks took the source side; the description lists the files | `cherry-pick-conflict` |

4. **Approve** (optional): [`cherry-pick-approve`](../cherry-pick-approve) approves an identical pick, or a resolved
   one whose conflicted files are all low risk, and sets it to merge when its checks pass. The `automerge` label on
   its own merges nothing.

## Resolving conflicts (`resolve-conflicts: true`)

Without it a conflict is settled as it always was: the source side wins, and now the PR says so. With it,
[`resolve.py`](resolve.py) gets a content conflict first:

- **No model when it is not needed.** Identical and clean picks never call one. Neither does a conflict that is not
  both sides editing the same text (a delete, a rename, a binary file), nor one over the caps (12 conflicts, 120,000
  characters of conflict and diff): those take the source side as before.
- **Two calls per conflicted pick**, both `claude-opus-5-5` at `medium` effort: one resolves, a second, independent
  one checks. They share their input as a cached prefix, so the check reads it at a tenth of the price. A cheaper
  model for the check is deliberately not used.
- **Only the conflicting lines are written.** The model returns the text that replaces each conflict; everything
  outside the markers is git's own merge. It can also say it is not sure, which ends the attempt.
- **Any doubt falls back.** Not confident, the check says no, the API fails or refuses, markers remain: the pick is
  redone with the source side winning and the PR says why it was not resolved.
- **Risk tier** comes from a rules file on the *target* branch (`risk-rules`, default `.github/cherry-pick-risk.json`):
  `{"low": [globs], "high": [globs]}`. High beats low, anything unlisted is medium, and no file means medium. The
  model has no say in the tier.

Spend: the `cost-usd` output, and through a gateway (`anthropic-base-url`) every call carries `x-tilda-job:
ci.cherry_pick`, `x-tilda-operation: cherry_pick_resolve|verify` and the PR as `x-correlation-id`. Tuning, as
environment variables on the step: `RESOLVE_MODEL`, `RESOLVE_EFFORT`, `RESOLVE_MAX_HUNKS`, `RESOLVE_MAX_CHARS`.

## Approving cherry-picks

A second job, in the same workflow run, with a different identity than the one that opened the PR:

```yaml
jobs:
  cherry-pick:
    outputs:
      pr-number: ${{ steps.cherry-pick.outputs.pr-number }}
      head-sha: ${{ steps.cherry-pick.outputs.head-sha }}
      identical: ${{ steps.cherry-pick.outputs.identical }}
      result: ${{ steps.cherry-pick.outputs.result }}
      tier: ${{ steps.cherry-pick.outputs.tier }}
      verified: ${{ steps.cherry-pick.outputs.verified }}
    steps:
      # ... mint the cherry-pick token, then:
      - id: cherry-pick
        uses: tildabio/actions/cherry-pick-pr@main
        # ...

  approve:
    needs: cherry-pick
    if: needs.cherry-pick.outputs.pr-number != ''
    runs-on: ubuntu-latest
    steps:
      - id: review-token
        uses: actions/create-github-app-token@v3
        with:
          app-id: ${{ secrets.TILDA_CODEAPPROVER_APP_ID }}
          private-key: ${{ secrets.TILDA_CODEAPPROVER_PRIVATE_KEY }}
      - uses: tildabio/actions/cherry-pick-approve@main
        with:
          github-token: ${{ steps.review-token.outputs.token }}
          pr-number: ${{ needs.cherry-pick.outputs.pr-number }}
          head-sha: ${{ needs.cherry-pick.outputs.head-sha }}
          identical: ${{ needs.cherry-pick.outputs.identical }}
          result: ${{ needs.cherry-pick.outputs.result }}
          tier: ${{ needs.cherry-pick.outputs.tier }}
          verified: ${{ needs.cherry-pick.outputs.verified }}
          target-branch: production
          author: 'tilda-gitbot[bot]'
          dry-run: ${{ vars.CHERRY_PICK_AUTO_APPROVE != 'true' }}
```

It approves when `identical` is true, or when `result` is `resolved`, `verified` is true and `tier` is `low`. It
re-reads the PR first and refuses if it is not open, a draft, not into `target-branch`, not at `head-sha`, or (with
`author`) not a single commit opened by that login. The approval is pinned to `head-sha`.

**A cherry-pick somebody opened by hand** has no job outputs. Give `source-branch` instead, on
`pull_request_target`, and the action works it out from the pull request (`match.sh`): it must name a PR merged into
`source-branch` (`#N` in its title, body or branch name, or a `cherry picked from commit` trailer) and be the same
patch as it.

```yaml
on:
  pull_request_target:
    types: [opened, reopened, synchronize, edited, ready_for_review]
    branches: [production]
# ...
      - uses: tildabio/actions/cherry-pick-approve@main
        with:
          github-token: ${{ steps.review-token.outputs.token }}
          pr-number: ${{ github.event.pull_request.number }}
          source-branch: master
          target-branch: production
```

The repository needs "Allow auto-merge" on, and its branch rules must accept the approving identity's review;
otherwise the PR stays approved and waits for a person. An approval is not withdrawn by a later push unless the
branch dismisses stale approvals.

Tests: `bash cherry-pick-pr/test.sh` and `python -m pytest cherry-pick-pr`.

## PR Body Format

```
Merge this PR into branch production: Yes
```

`decision-pattern` (a custom regex) still works for callers that set it, but bypasses the shared parser: leave it empty.

## Complete Workflow Example

```yaml
name: Bidirectional Cherry Pick

on:
  pull_request:
    types: [closed]
    branches: [master, production]

jobs:
  cherry-pick-to-production:
    name: Cherry pick to production
    runs-on: ubuntu-latest
    if: |
      github.event.pull_request.merged == true &&
      github.event.pull_request.base.ref == 'master'

    steps:
      - name: Cherry pick to production
        id: cherry-pick
        uses: tildabio/actions/cherry-pick-pr@main
        with:
          source-branch: 'master'
          target-branch: 'production'
          github-token: ${{ secrets.GH_PAT }}
          pr-body: ${{ github.event.pull_request.body }}

  cherry-pick-to-master:
    name: Cherry pick to master
    runs-on: ubuntu-latest
    if: |
      github.event.pull_request.merged == true &&
      github.event.pull_request.base.ref == 'production'

    steps:
      - name: Cherry pick to master
        id: cherry-pick
        uses: tildabio/actions/cherry-pick-pr@main
        with:
          source-branch: 'production'
          target-branch: 'master'
          github-token: ${{ secrets.GH_PAT }}
          pr-body: ${{ github.event.pull_request.body }}

  notify-on-failure:
    name: Notify on failure
    runs-on: ubuntu-latest
    if: always()
    needs: [cherry-pick-to-production, cherry-pick-to-master]

    steps:
      - name: Send notification
        if: |
          needs.cherry-pick-to-production.result == 'failure' ||
          needs.cherry-pick-to-master.result == 'failure'
        uses: tildabio/actions/gchat-notify@kaniko-builds
        with:
          user-to-mention: ${{ github.event.pull_request.user.login }}
          job-results: |
            {
              "cherry-pick": "${{ needs.cherry-pick-to-production.result || needs.cherry-pick-to-master.result }}"
            }
```

## License

MIT

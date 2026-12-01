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

## Outputs

| Output | Description |
|--------|-------------|
| `should-cherry-pick` | Whether the cherry-pick should proceed (`true`/`false`) |
| `cherry-pick-status` | Status of the operation (`success`/`skipped`/`failed`) |
| `pr-number`, `pr-url` | The cherry-pick pull request |
| `head-sha` | The cherry-pick commit that was pushed |
| `result` | `clean` (applied as written) or `conflict` (resolved by taking the source side) |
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
   | conflict | Conflicting hunks took the source side; the description lists the files | `cherry-pick-conflict` |

4. **Approve** (optional): [`cherry-pick-approve`](../cherry-pick-approve) approves an identical pick and sets it to
   merge when its checks pass. The `automerge` label on its own merges nothing.

## Approving identical cherry-picks

A second job, in the same workflow run, with a different identity than the one that opened the PR:

```yaml
jobs:
  cherry-pick:
    outputs:
      pr-number: ${{ steps.cherry-pick.outputs.pr-number }}
      head-sha: ${{ steps.cherry-pick.outputs.head-sha }}
      identical: ${{ steps.cherry-pick.outputs.identical }}
    steps:
      # ... mint the cherry-pick token, then:
      - id: cherry-pick
        uses: tildabio/actions/cherry-pick-pr@main
        # ...

  approve:
    needs: cherry-pick
    if: needs.cherry-pick.outputs.identical == 'true'
    runs-on: ubuntu-latest
    steps:
      - id: review-token
        uses: actions/create-github-app-token@v3
        with:
          app-id: ${{ secrets.TILDA_CODEREVIEW_APP_ID }}
          private-key: ${{ secrets.TILDA_CODEREVIEW_PRIVATE_KEY }}
      - uses: tildabio/actions/cherry-pick-approve@main
        with:
          github-token: ${{ steps.review-token.outputs.token }}
          pr-number: ${{ needs.cherry-pick.outputs.pr-number }}
          head-sha: ${{ needs.cherry-pick.outputs.head-sha }}
          identical: ${{ needs.cherry-pick.outputs.identical }}
          target-branch: production
          author: 'tilda-gitbot[bot]'
          dry-run: ${{ vars.CHERRY_PICK_AUTO_APPROVE != 'true' }}
```

It re-reads the PR before approving and refuses if it is not open, not into `target-branch`, not at `head-sha`, not
a single commit, or not opened by `author`. The approval is pinned to `head-sha`. The repository needs "Allow
auto-merge" on, and its branch rules must accept the approving identity's review; otherwise the PR stays approved
and waits for a person. Tests: `bash cherry-pick-pr/test.sh`.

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

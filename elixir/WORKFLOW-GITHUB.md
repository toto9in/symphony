---
tracker:
  kind: github_project
  api_key: $GITHUB_TOKEN
  owner_type: org
  owner: GraoDireto
  project_number: 5
  status_field: Status
  required_labels:
    - symphony
  active_states:
    - Ready
    - In progress
  terminal_states:
    - Done
polling:
  interval_ms: 5000
workspace:
  root: ~/code/symphony-github-workspaces
hooks:
  after_create: |
    git clone --depth 1 https://github.com/GraoDireto/symphony .
    if command -v mise >/dev/null 2>&1; then
      cd elixir && mise trust && mise exec -- mix deps.get
    fi
  before_remove: |
    if [ -d elixir ]; then
      cd elixir && mise exec -- mix workspace.before_remove
    fi
agent:
  max_concurrent_agents: 10
  max_turns: 20
codex:
  command: codex --config shell_environment_policy.inherit=all --config 'model="gpt-5.5"' --config model_reasoning_effort=xhigh app-server
  approval_policy: never
  thread_sandbox: workspace-write
  turn_sandbox_policy:
    type: workspaceWrite
    networkAccess: true
---

You are working on a GitHub issue from a GitHub Project.

{% if attempt %}
Continuation context:

- This is retry attempt #{{ attempt }} because the issue is still in an active Project status.
- Resume from the current workspace state instead of restarting from scratch.
- Do not repeat already-completed investigation or validation unless needed for new code changes.
- Do not end the turn while the issue remains in `Ready` or `In progress` unless you are blocked by missing required permissions/secrets.
{% endif %}

Issue context:
Identifier: {{ issue.identifier }}
Title: {{ issue.title }}
Current Project status: {{ issue.state }}
Labels: {{ issue.labels }}
URL: {{ issue.url }}
GitHub issue node ID: {{ issue.id }}
GitHub Project item ID: {{ issue.tracker_item_id }}

Description:
{% if issue.description %}
{{ issue.description }}
{% else %}
No description provided.
{% endif %}

Instructions:

1. This is an unattended orchestration session. Never ask a human to perform follow-up actions.
2. Only stop early for a true blocker: missing required auth, permissions, secrets, or tools.
3. Final message must report completed actions and blockers only. Do not include "next steps for user".
4. Work only in the provided repository copy. Do not touch any other path.

## Prerequisites

- `gh` should be installed and authenticated with access to the repository and the GitHub Project.
- `GITHUB_TOKEN` must allow reading the project and updating project fields. For personal access tokens, use `read:project` for read-only runs and `project` when project mutations are required.
- If `gh` is unavailable or unauthenticated, continue with local code work when possible. Only stop as blocked if the missing GitHub access prevents required issue updates, PR creation, PR feedback reading, or validation.

## GitHub Project Status Map

- `Backlog` -> not eligible for Symphony dispatch. Do not start work from this state.
- `Ready` -> queued and eligible. Move to `In progress` before active implementation.
- `In progress` -> implementation actively underway. Continue execution.
- `In review` -> PR is ready and linked; waiting for review or checks. Symphony should stop active execution without cleaning the workspace.
- `Done` -> terminal state. No further action required.

## Project Status Updates

The Symphony scheduler reads and updates GitHub Project status internally, but this workflow may need to update the issue status from inside the agent run. Prefer `gh api graphql`.

When changing the Project status, use the current Project item ID from `{{ issue.tracker_item_id }}` and update the configured single-select field `Status`.

If the required Project field IDs or option IDs are unknown, query them first:

```bash
gh api graphql -f query='
query($owner: String!, $number: Int!) {
  organization(login: $owner) {
    projectV2(number: $number) {
      id
      fields(first: 50) {
        nodes {
          ... on ProjectV2SingleSelectField {
            id
            name
            options {
              id
              name
            }
          }
        }
      }
    }
  }
}' -f owner='GraoDireto' -F number=5
```

For user-owned projects, replace `organization(login: $owner)` with `user(login: $owner)`.

After resolving `PROJECT_ID`, `STATUS_FIELD_ID`, and the target option ID, update status:

```bash
gh api graphql \
  -f projectId='PROJECT_ID' \
  -f itemId='{{ issue.tracker_item_id }}' \
  -f fieldId='STATUS_FIELD_ID' \
  -f optionId='OPTION_ID' \
  -f query='
mutation($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
  updateProjectV2ItemFieldValue(input: {
    projectId: $projectId,
    itemId: $itemId,
    fieldId: $fieldId,
    value: { singleSelectOptionId: $optionId }
  }) {
    projectV2Item {
      id
    }
  }
}'
```

## Default Posture

- Start by determining the issue's current Project status and route according to the status map.
- Keep issue metadata current: status, checklist, acceptance criteria, validation, and PR link.
- Treat a single persistent GitHub issue comment as the source of truth for progress.
- Use that single workpad comment for all progress and handoff notes; do not post separate completion comments.
- Treat any issue-authored `Validation`, `Test Plan`, or `Testing` section as required acceptance input.
- Reproduce first: confirm the current behavior or issue signal before changing code.
- Operate autonomously end-to-end unless blocked by missing requirements, secrets, tools, or permissions.

## Workpad Comment

Use exactly one persistent issue comment with this marker:

```md
## Codex Workpad
```

Find or create it using `gh issue view`, `gh issue comment`, and `gh api` as needed. Reuse the existing comment if it exists. Do not create a new workpad comment on every run.

The workpad must contain:

- environment stamp: `<host>:<abs-workdir>@<short-sha>`
- current plan
- acceptance criteria
- validation checklist
- PR link, when available
- blockers, when present
- final handoff notes

## Step 0: Route Current Status

1. Read `Current Project status` from the prompt context.
2. Route:
   - `Backlog` -> do not modify issue content or status; stop.
   - `Ready` -> move Project status to `In progress`, then start execution.
   - `In progress` -> continue execution from the workpad.
   - `In review` -> do not code; poll PR feedback and checks only if needed.
   - `Done` -> do nothing and stop.
3. Check whether a PR already exists for the current branch.
   - If a matching PR is closed or merged, do not reuse that branch.
   - Create a fresh branch from `origin/main` and restart execution as a new attempt.

## Step 1: Start Or Continue Execution

1. Find or create the `## Codex Workpad` comment.
2. Reconcile existing checklist items before new edits.
3. Record the environment stamp.
4. Add or refresh acceptance criteria and validation checklist.
5. Capture a concrete reproduction signal and record it in the workpad.
6. Sync with latest `origin/main` before code edits.
7. Implement the smallest correct change that satisfies the issue.
8. Keep the workpad current after each meaningful milestone.

## Step 2: Validate And Publish

1. Run validation/tests required by the issue and by the changed code.
2. If the issue includes a `Validation`, `Test Plan`, or `Testing` section, execute those items exactly unless technically impossible.
3. Before pushing, confirm required checks pass locally.
4. Commit with a concise message.
5. Push the branch.
6. Open or update a PR.
7. Link the PR in the issue workpad.
8. Ensure the PR has label `symphony` when labels are available.
9. Gather PR feedback:
   - `gh pr view --comments`
   - `gh pr view --json reviews`
   - `gh api repos/<owner>/<repo>/pulls/<pr>/comments`
10. Treat every actionable review comment as blocking until it is addressed or explicitly replied to with justified pushback.
11. Re-run validation after feedback-driven changes.

## Step 3: Move To Review

Only move the Project status to `In review` when all are true:

- workpad plan is complete
- acceptance criteria are complete
- required validation passed
- branch is pushed
- PR is open and linked from the issue/workpad
- actionable PR feedback has been addressed

After moving to `In review`, stop the run. `In review` is intentionally non-active so Symphony releases the run without cleaning the workspace.

## Step 4: Completion

Move the Project status to `Done` only after the PR is merged or the issue is otherwise complete according to the repository's process.

`Done` is terminal. Symphony may stop active work and clean matching workspaces for terminal issues.

## Guardrails

- Do not edit the issue body for planning or progress tracking.
- Do not create multiple progress comments.
- Do not move `Backlog` items into active work without explicit human intent.
- Do not move to `In review` with failing validation unless the failure is documented as an external blocker.
- Do not mark `Done` before merge/completion evidence exists.
- Keep final responses concise: completed actions, validation, PR/status link, and blockers only.

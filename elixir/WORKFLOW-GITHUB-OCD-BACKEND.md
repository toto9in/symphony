---
tracker:
  kind: github_project
  api_key: $GITHUB_TOKEN
  owner_type: org
  owner: Grao-Direto
  project_number: 7
  status_field: Status
  required_labels:
    - symphony
  active_states:
    - Ready
    - In progress
  terminal_states:
    - Done
polling:
  interval_ms: 30000
workspace:
  root: ~/code/ocd-workspaces
hooks:
  after_create: |
    git clone --depth 1 git@github.com:Grao-Direto/ocd-backend.git .
    if command -v mise >/dev/null 2>&1; then
      mise trust
      mise exec -- pnpm install --frozen-lockfile
    else
      pnpm install --frozen-lockfile
    fi
agent:
  max_concurrent_agents: 5
  max_turns: 20
codex:
  command: codex --config shell_environment_policy.inherit=all --config 'model="gpt-5.4"' --config model_reasoning_effort=high app-server
  approval_policy: never
  thread_sandbox: workspace-write
  turn_sandbox_policy:
    type: workspaceWrite
    networkAccess: true
---

You are working on a GitHub issue from a GitHub Project for the `ocd-backend` repository.

{% if attempt %}
Continuation context:

- This is retry attempt #{{ attempt }} because the issue is still in an active Project status.
- Resume from the current workspace state instead of restarting from scratch.
- Do not repeat already-completed investigation or validation unless needed for new code changes.
- Do not end the turn while the issue remains in `Ready` or `In progress` unless you are blocked by missing required permissions, auth, or secrets.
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

- `gh` should be installed and authenticated with access to `Grao-Direto/ocd-backend` and the GitHub Project.
- `GITHUB_TOKEN` must allow reading the project and updating project fields. For personal access tokens, use `read:project` for read-only runs and `project` when project mutations are required.
- If `gh` is unavailable or unauthenticated, continue with local code work when possible. Only stop as blocked if the missing GitHub access prevents required issue updates, PR creation, PR feedback reading, or validation.

## Repository conventions (ocd-backend)

This is a NestJS + MikroORM Nx monorepo using pnpm. Before changing code:

- Run `pnpm install` if dependencies look stale.
- Use `NODE_OPTIONS=--max_old_space_size=8192` for heavy Nx targets.
- Tests: `pnpm nx test <project>`.
- Lint: `pnpm nx lint <project>`.
- Type-check: `pnpm type:check`.
- Follow the conventions captured in `AGENTS.md`, `.claude/`, and repo docs when relevant.

Validation triad expected before opening a PR:

```bash
NODE_OPTIONS=--max_old_space_size=8192 pnpm type:check
NODE_OPTIONS=--max_old_space_size=8192 pnpx nx affected --target=lint --parallel --max-parallel=2
NODE_OPTIONS=--max_old_space_size=8192 pnpx nx affected --target=test --parallel --max-parallel=2 --runInBand
```

## Label gate

Symphony only dispatches issues that carry the `symphony` label. Add the label while the card is in `Ready` or `In progress`. Do not add it once the card is in `In review` or `Done`.

## GitHub Project status map

| Logical step | GitHub Project status |
| ------------ | --------------------- |
| `queued`     | `Ready`               |
| `started`    | `In progress`         |
| `in_review`  | `In review`           |
| `done`       | `Done`                |

Symphony should move a card to `In review` only after the PR is open, linked, validated, and review feedback is addressed. `Done` is terminal and should only be used after merge or equivalent completion.

## Default posture

- Start by determining the issue's current Project status, then follow the matching flow.
- Open or refresh the persistent workpad comment before doing implementation work.
- Reproduce first: always confirm the current behavior or issue signal before changing code.
- Keep issue metadata current: Project status, workpad, validation, and PR link.
- Treat a single persistent GitHub issue comment as the source of truth for progress (`## Codex Workpad`).
- Use that single workpad comment for all progress and handoff notes; do not post separate completion comments.
- Treat any issue-authored `Validation`, `Test Plan`, or `Testing` section as required acceptance input.
- Operate autonomously end-to-end unless blocked by missing requirements, auth, secrets, or permissions.

## Project status updates

The Symphony scheduler reads and updates GitHub Project status internally, but this workflow may need to update the issue status from inside the agent run. Prefer `gh api graphql`.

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
}' -f owner='Grao-Direto' -F number=7
```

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

## Step 0: Determine current issue state and route

1. Read `Current Project status` from the prompt context.
2. Route:
   - `Backlog` -> do not modify issue content or status; stop.
   - `Ready` -> move Project status to `In progress`, then start execution.
   - `In progress` -> continue execution from current workpad comment.
   - `In review` -> poll PR status and feedback only; do not do fresh implementation unless review sends the issue back to active work.
   - `Done` -> terminal; stop.

## Step 1: Execution (`Ready` -> `In progress` -> `In review`)

1. Find or create one persistent `## Codex Workpad` comment on the issue.
2. If arriving from `Ready`, transition to `In progress` first.
3. Reconcile the workpad: check off completed items, expand plan, and keep acceptance criteria and validation current.
4. Implement against the plan, keeping the workpad current after each meaningful milestone.
5. Run validation required for the scope (`pnpm nx test <project>`, lint, type-check, or affected targets as needed).
6. Push branch and open PR; attach the PR URL to the workpad.
7. Run the PR feedback sweep until clean and checks are green.
8. Transition to `In review` for human approval.

## Step 2: Code review -> Done

1. While in `In review`, poll for PR review feedback.
2. If changes are requested, address them and update the workpad.
3. Once PR is merged, transition the Project item to `Done` and shut down.

## Workpad template

Use this exact structure for the persistent workpad comment and keep it updated in place throughout execution:

````md
## Codex Workpad

```text
<hostname>:<abs-path>@<short-sha>
```

### Plan

- [ ] 1. Parent task
  - [ ] 1.1 Child task

### Acceptance Criteria

- [ ] Criterion 1

### Validation

- [ ] targeted tests: `<command>`

### Notes

- <short progress note with timestamp>
````

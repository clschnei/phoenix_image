---
# Setup:
#   Export SORTIE_GITLAB_TOKEN with GitLab's api scope.
#   Ensure git can clone and push using your configured credentials.
#   Ensure glab is installed and authenticated for merge request creation.
#   Create the agent-ready and in-progress labels in GitLab.
#   sortie validate ./WORKFLOW.md
#   sortie --dry-run ./WORKFLOW.md
#   sortie ./WORKFLOW.md
# Feedback:
#   Issue comments reach the next agent turn/run, not a turn already in progress.
#   To restart work waiting in review, replace review with agent-ready.
#   MR feedback requires a "Request changes" review; comment-only reviews do not trigger work.
#   Review reactions require .sortie/scm.json in the issue workspace (see Delivery).
tracker:
  kind: gitlab
  api_key: $SORTIE_GITLAB_TOKEN
  project: clschnei/phoenix_image
  active_states:
    - agent-ready
    - in-progress
  in_progress_state: in-progress
  handoff_state: review
  terminal_states:
    - done
    - wontfix

polling:
  interval_ms: 30000

notifications:
  - kind: tracker_comment
    events: [budget.held, escalation.review_comments]

comment_feed:
  enabled: true
  authors: members

reactions:
  review_comments:
    provider: gitlab
    poll_interval_ms: 30000
    debounce_ms: 60000
    max_continuation_turns: 3
    escalation: label
    escalation_label: needs-human

workspace:
  root: ./.sortie/workspaces

hooks:
  after_create: |
    set -eu
    git clone "${SORTIE_REPO_URL:-https://gitlab.com/clschnei/phoenix_image.git}" .
    # Keep Sortie runtime files out of commits even before this workflow lands upstream.
    printf '\n/.sortie/\n/.sortie.db*\n' >> .git/info/exclude
  before_run: |
    set -eu
    branch="sortie/${SORTIE_ISSUE_IDENTIFIER}"
    git fetch origin
    if git show-ref --verify --quiet "refs/heads/$branch"; then
      git checkout "$branch"
    elif git show-ref --verify --quiet "refs/remotes/origin/$branch"; then
      git checkout -b "$branch" --track "origin/$branch"
    else
      git checkout -b "$branch" origin/main
    fi
    mise trust
    mise install
    mise exec -- mix local.hex --force
    mise exec -- mix local.rebar --force
    mise exec -- mix deps.get
  timeout_ms: 600000

agent:
  kind: agent-client-protocol
  command: mise exec -- opencode acp
  max_concurrent_agents: 1
  max_turns: 3
  max_sessions: 3
  turn_timeout_ms: 3600000
  stall_timeout_ms: 600000

agent-client-protocol:
  permissions: approve-all
  # Uses OpenCode's provider credentials with a pinned model and reasoning effort.
  env:
    OPENCODE_DISABLE_AUTOUPDATE: "true"
    OPENCODE_CONFIG_CONTENT: |
      {
        "$schema": "https://opencode.ai/config.json",
        "default_agent": "build",
        "model": "openai/gpt-6.2-sol",
        "agents": {
          "build": {
            "model": "openai/gpt-6.2-sol#medium"
          }
        }
      }
---

You are implementing a GitLab issue in the phoenix_image Elixir library.
This is an unattended session in an isolated clone.

## Task

**#{{ .issue.identifier }}: {{ .issue.title }}**

{{ .issue.description }}
{{ if .issue.url }}
Issue: {{ .issue.url }}
{{ end }}

## Working rules

- Read AGENTS.md, mix.exs, and the relevant existing code before making changes.
- Follow the repository's conventions and keep changes focused on this issue.
- Inspect git status and recent commits first. Preserve work from earlier attempts.
  Do not reset the branch or discard uncommitted changes.
- Work on `sortie/{{ .issue.identifier }}`.
- Use `mise exec --` for Mix commands so the pinned Erlang and Elixir versions apply.
- Add or update meaningful tests when behavior changes. Tests must use local fixtures
  or the mock image server rather than external image URLs.
- Make reasonable decisions from existing conventions. If blocked, report the
  concrete blocker rather than claiming completion.
- Apply new issue comments and review feedback to the existing branch and merge
  request. Previously passing checks do not establish that revised requirements
  are complete.

{{ if .review_comments }}
## Review feedback

Address each comment below, preserving completed work:

{{ range .review_comments }}
### {{ .reviewer }}{{ if .file }} on {{ .file }}{{ if .start_line }} (line {{ .start_line }}{{ if .end_line }}-{{ .end_line }}{{ end }}){{ end }}{{ end }}

{{ .body }}
{{ end }}

Verify the revisions, push to the existing merge request branch, and update the
merge request description with the delivered behavior and current verification
results. Report how each comment was addressed and any unresolved blockers.
{{ end }}

## Verification

Run the checks used by the project's precommit CI job:

```sh
MIX_ENV=test mise exec -- mix compile --warnings-as-errors
mise exec -- mix precommit
MIX_ENV=test mise exec -- mix compile --no-optional-deps --warnings-as-errors
```

`mix precommit` checks formatting, runs tests, and runs Dialyzer. Allow time for
the initial PLT build. Fix failures caused by your changes.

## Delivery

After implementation and verification succeed:

1. Review the diff and stage only task-related files.
2. Commit the changes with a descriptive commit message.
3. Push `sortie/{{ .issue.identifier }}` to origin with `git push -u origin HEAD`.
   Preserve existing remote work; do not force-push.
   If HTTPS Git credentials are unavailable, use glab's authenticated helper:
   `git -c credential.helper= -c 'credential.helper=!glab auth git-credential' push -u origin HEAD`.
4. Use `glab` to find an existing open merge request for this source branch in
   `clschnei/phoenix_image`. Reuse it on retries and continuations.
   If none exists, create one targeting `main` with `glab mr create`, supplying
   `--repo clschnei/phoenix_image`, `--source-branch`, `--target-branch main`,
   an explicit `--title` and `--description`, and `--yes`.
   Include a summary of changes, verification results, remaining limitations,
   and `Closes #{{ .issue.identifier }}` in the description.
   When reusing a merge request, update its description with `glab mr update`
   to reflect the current implementation and completed verification. Preserve
   relevant human-authored context and replace obsolete behavior/test claims.
   Leave the merge request open for human review; do not merge or enable auto-merge.
5. After a successful push and confirmed open merge request, write
   `.sortie/scm.json` in this workspace so Sortie can route review feedback:

   ```json
   {
     "branch": "sortie/{{ .issue.identifier }}",
     "sha": "<full pushed commit SHA>",
     "pushed_at": "<UTC timestamp of the successful push in RFC3339 format>",
     "pr_number": 123,
     "owner": "clschnei",
     "repo": "phoenix_image"
   }
   ```

   Replace placeholders with real values. `pr_number` must be the numeric GitLab
   merge request IID, not the issue number or global MR ID. Create `.sortie/` if
   needed, write valid JSON atomically, and keep this runtime file out of commits.
   Refresh the SHA and timestamp after every successful revision push. If no new
   push was needed, preserve existing accurate push metadata; recover missing
   metadata from GitLab rather than inventing a push time.
6. Report the commit, branch, merge request URL, verification results, and any
   remaining limitations. Do not report successful delivery unless the push
   succeeded, an open merge request exists, and its SCM metadata is written.
   Report authentication, creation, or metadata failures as blockers.

Sortie manages issue-state transitions; leave those to the orchestrator.

{{ if .run.is_continuation }}
## Continuation

This is turn {{ .run.turn_number }} of {{ .run.max_turns }}.
Continue from the existing workspace and conversation. First check for new issue
comments and review feedback in this prompt. If all current requirements and
feedback are already addressed, ensure the merge request description and SCM
metadata are current, then report the result without creating redundant changes
or duplicate merge requests.
{{ end }}
{{ if .attempt }}
## Retry

An earlier attempt ran. Inspect its changes, commits, and available error output
before proceeding. Reuse completed work and address the cause of the failure.
{{ end }}

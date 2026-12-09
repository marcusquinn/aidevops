## What

Add `repo-activity-digest.py`: a deterministic, read-only daily activity digest for one GitHub repository, rendered as Markdown sized for a chat message, and document posting it into a chat-agent channel with `chat-agent-helper.sh post` from a single-owner routine adapter.

## Why

Teams that talk to a chat agent (Nextcloud Talk) want one daily message in an updates channel: what shipped, what is in progress, and who did what on human-originated (`origin:interactive`) issues, with links to look closer. Worker-heavy repositories merge dozens of PRs a day, so the digest must summarise automated work and list human work.

## How

- New `.agents/scripts/repo-activity-digest.py` (stdlib + `gh`): window `--hours` (default 24), sections for releases, merged PRs by people (`origin:interactive`) with authors, automated merged PRs grouped by conventional type with a few feature/fix highlights, issues opened/closed, `origin:interactive` issue activity (opened by, assignees, closing PR and its author), chat-filed issues by marker label (requester labels), and GitHub search links for the window.
- Omits items labelled `security`/`security-review`; caps each section; output under Talk's message limit.
- `.agents/services/communications/chat-agent.md`: short "Daily digest" note.

### Files Scope

- .agents/scripts/repo-activity-digest.py
- .agents/services/communications/chat-agent.md

## Acceptance

- `repo-activity-digest.py --repo <owner/repo> --hours 24` prints Markdown for a real repository without errors; `--json` emits the gathered data.
- Qlty smells clean; `py_compile` passes.

## Verification

Run against a busy private repository and post one digest into a test chat channel via `chat-agent-helper.sh post`.

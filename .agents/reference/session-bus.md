<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Session bus: presence and messages between OpenCode sessions

Live OpenCode sessions on one machine can see each other and exchange short messages. Agents use it instead of asking the user to relay text between terminals or to check what another session is doing.

- Scope: OpenCode 1.x, OpenCode 2, and Antigravity (`agy` App/CLI) sessions on the same machine and user; all share one store, so OpenCode and Antigravity sessions can discover and message each other. Claude Code and other runtimes are not covered yet.
- Plan and decisions: `todo/plans/opencode-session-bus.md` (t18886, GH#37149; OpenCode 2: t18888, GH#37157).
- The old mailbox (`mail-helper.sh`, `reference/mailbox.md`) is unchanged; its retirement is a separate owner decision.

## Use from a session

Tool `aidevops_sessions` (interactive TUI, `serve` and ACP processes only):

| Action | Arguments | Effect |
| --- | --- | --- |
| `list` | — | Up to 20 live sessions: handle, repo, branch, issue/PR, busy/idle, current task. Same-repo sessions first. |
| `show` | `to` | One session in detail. |
| `who` | `to` | Every other live session (interactive or pulse worker) on an issue, PR, repo, worktree or file path. Never fails on several matches. A miss on `#N`/`PR#N` names the GitHub read that shows a claim from another runner. |
| `send` | `to`, `text` | Info message. Delivered at the recipient's next tool result, or at its next turn if it is idle. Never wakes it. |
| `ask` | `to`, `text`, optional `wait_seconds` (1–120) | Question. Wakes an idle recipient. The reply arrives in the asking session, or in this call's result when `wait_seconds` is set. |
| `reply` | `re`, `text` | Answer an `ask` this session received (`re` = its message ID). |
| `inbox` | — | Claims pending messages now, then lists unanswered asks and recent traffic (truncated previews). |
| `read` | `re` | Read one received or sent message in full (read-only; `re` = its message ID). Preserves `[aidevops session-bus]` framing without claiming pending messages. |
| `notify-when-idle` | `to` | One idle notice when a busy session next goes idle. |
| `watch-release` | `to` (`owner/repo`), optional `text: "off"` | Release-lane notices for 7 days; see [Release notices](#release-notices-t18896). |
| `watch-issue` | `to` (`owner/repo#N` or `#N`), optional `text: "off"`; no `to` lists watches | Progress pointers on an issue or PR from any runner for 7 days; see [Issue watches](#issue-watches-t19157). |
| `chat-wake` | `text: "on"` or `"off"` | Persist owner-chat wake opt-in for this caller's root session only; `to` is rejected. |
| `keepalive` | `text: "on"` or `"off"`, optional `hours` (1–72, default 24) | Opt this caller's root session in or out of idle wakes; see [Mission keepalive](#mission-keepalive-t19047). `to` is rejected. |

`to` accepts a session ID, `@<id>` (the last 6 session-ID characters), handle, `#<issue>`, `PR#<n>`, repo name, worktree path or `channel:<app>:<channel>` (a binding; see below). Exact matches win; if several live sessions match, the call fails and lists the candidates. Sending to yourself is rejected. The sender is always the caller's root session, taken from the tool context, never from arguments.

Copy `@<id>` from an interactive session title or `aidevops sessions list`, `show` or `who`. For example, `aidevops sessions show @abc123` checks the target before `aidevops sessions send @abc123 "Ready for review"`. An explicit address matches only a live session ID suffix, never text in another title. Use the full session ID for offline delivery or ambiguous addresses.

OpenCode appends `· @<id>` to named interactive roots (GH#37630). OpenCode 2 also repairs missing addresses when execution starts; it leaves untitled sessions to native title generation. The terminal tab shows the same address. The `agy` CLI uses its window title; Antigravity App exposes the address in session-start metadata and the bus listing, not its native conversation name. Presence titles and JSON stay undecorated. Subagents and headless worker titles carry no token. `AIDEVOPS_SESSION_TITLE_ID=false` disables automatic address decoration.

### Subagents and waiting for a reply

A subagent's `aidevops_sessions` call acts for its root session. Subagents have no presence, are never message targets, and receive no delivery, so a plain `ask` reply lands in the root's inbox after the subagent has finished. Recipients see a subagent's message as `from <root-handle> (via subagent <agent>)`; `via` is advisory and the sender identity is still the root session.

Use `ask` with `wait_seconds` when a subagent (or any tool call) needs one fact from another live session before it continues:

- The call sends the ask, then polls once per second for the reply whose `re` is that ask and returns it, framed, in its own result. The root session does not receive it a second time.
- While the wait is active, the root's busy and idle delivery skip that one reply (an in-memory reservation); other messages are unaffected. The reservation ends when the call returns, times out or is aborted.
- On timeout the result gives the ask ID, and the reply arrives later through normal delivery. Cancelling the tool call ends the wait.
- At most 2 waits per root session at once; a third is refused before anything is sent. Waits add no sends or wakes beyond the ask itself.

## Use from a shell

```bash
aidevops sessions list [--all] [--json] [--redact] # redact omits title, repo, branch, worktree and directory
aidevops sessions chat-wake <target> on      # default off; use off to revoke
aidevops sessions keepalive <target> on|off [--hours N]  # mission keepalive, default off; see Mission keepalive
aidevops sessions keepalive status [--json]  # opted-in sessions: idle time, next wake, skip reason; sends nothing
aidevops sessions show '#123'
aidevops sessions who '#123' src/a.sh [--repo owner/repo] [--json]  # all live sessions on any target; no match: empty stdout, note on stderr
aidevops sessions send <target> "text"        # or --text-file <path>, or - for stdin
aidevops sessions ask <target> "question"
aidevops sessions ask <target> "question" --wait 60  # prints the reply and acknowledges it in outbox/cli (exit 0); exit 2 on timeout, printing the ask ID
aidevops sessions reply <msg-id> "answer"     # from an OpenCode session's shell; how a worker answers an ask
aidevops sessions send <target> --sender pulse --text-file <path>  # named sessionless sender (origin cli:pulse)
aidevops sessions inbox [<session-id>]        # read-only view
aidevops sessions read <msg-id> [<session-id>] [--json]  # read one message in full (read-only)
aidevops sessions outbox cli [--ack <msg-id>] # replies to asks sent from a shell
aidevops sessions prune                       # dead presence, messages older than 7 days, stale bindings
aidevops sessions watch-release owner/repo [--off]  # from an OpenCode session's shell; release-lane notices
aidevops sessions watch-issue owner/repo#N [--new] [--off]  # from an OpenCode session's shell; issue watch
aidevops sessions watches [--all] [--json]    # this session's issue watches (--all: every session's)
aidevops sessions bind <app> <channel> <target> [--actor <id>] [--server <url>]
aidevops sessions unbind <app> <channel>
aidevops sessions bindings [--app <app>] [--json]
aidevops sessions launch --bind <app>:<channel> --title "Issue #N: …" --actor <entity-id> \
  [--server http://127.0.0.1:4096] [--directory <abs-path>] --text-file <path>
```

Inside an OpenCode shell, `AIDEVOPS_OPENCODE_SESSION_ID` makes the shell the sender, so replies return to that session. Outside one, the sender is `shell:<user>` and replies go to `outbox/cli/`. `--sender <label>` (1–32 lowercase letters, digits or dashes) names a sessionless sender: origin `cli:<label>`, its own 10-per-minute rate key, and the same trust as any same-user shell. The label is attribution, not authority.

Exit codes: 0 ok; 1 error or refusal; 2 `ask --wait` timeout; 3 a `channel:` target's bound session is not live; 4 `launch` created a session but could not bind, opt in or ask.

### Channel bindings and launch (t18892)

Gateways call these instead of keeping their own room → session maps.

- `bind` writes `bindings/<app>/<channel>.json` (`{ v: 1, app, channel, session_id, actor, server, created_at, updated_at }`). The target is resolved once, at bind time. Binding the same session again is a no-op; a different session replaces it (last atomic write wins; `bindings --json` shows the winner with a computed `live` flag).
- `<app>` and `<channel>` follow the chat-origin rules (`[a-z0-9-]{1,32}`, `[A-Za-z0-9._:@!#+=-]{1,128}`). A leading `.`, `..` anywhere, `/` or an empty part is rejected.
- Any `send`, `ask` or `show` target may be `channel:<app>:<channel>`. It resolves only through the binding and only to a live session. If the bound session is not live, the command exits 3 and says so; it never picks another session and never queues for the dead one. The `aidevops_sessions` tool accepts the same targets.
- `launch` first checks that `--actor` is the verified owner for `chat:<app>:<channel>` (the t18891 rules; the task text is scanned too). Anything else is refused before any server call. It then calls `POST <server>/session` with `{ title }` (and `?directory=` when `--directory` is set; without it the session uses the server's own directory). After the server returns a session ID it writes the binding, sets `chat-wake on` for that session, and sends the text as a chat-origin `ask` from the owner. The server's plugin lists and wakes it like any other session; the reply lands in `outbox/<app>/`.
- `--server` defaults to `http://127.0.0.1:4096`. Plain `http` is accepted only for `localhost`, `127.0.0.1` and `[::1]`; any other host must use `https`. URLs with credentials, a query or a fragment are refused, and so is any redirect from the server. The bus is local files, so the server must run on this host (a remote `opencode serve` needs its own gateway there).
- Failures: a refused connection creates nothing (exit 1). A timeout, other transport failure, or answer without a usable session ID leaves creation uncertain (exit 1): check the server's session list before retrying to avoid duplicates. Do not assume a server error makes retrying safe either. If bind, opt-in or ask fails after creation, `launch` prints the session ID and exits 4 (`--json`: `session_id`, `failed_step`). If the ask failed, check the session inbox and transcript before resubmitting: the task may already be queued or delivered. If it needs resubmission, enable `chat-wake` for the session if needed, then use `ask` with `--origin chat:<app>:<channel>` and the verified owner `--actor` (`send` cannot wake an idle session or request a reply). Before using `ask channel:…`, confirm with `bindings --json` that the channel is bound to the reported session ID, or bind it with `bind`; a failed bind may leave an older binding that would send to a different session. Alternatively, ask the session ID directly, or delete the session on the server.
- A `serve` process inherits the starting shell's environment. Started from a headless worker shell (`AIDEVOPS_WORKER_ID`, `*_HEADLESS`), its sessions publish read-only `headless` presence and cannot be messaged.

## Delivery

Each plugin process polls its root sessions' inboxes every 5 seconds and delivers through the first channel that applies. Every channel persists the text in the session transcript.

| Recipient state | OpenCode 1.x channel | OpenCode 2 channel |
| --- | --- | --- |
| Running tools | Appended to the next tool result (`tool.execute.after`) | Same (`tool` hook `execute.after`, completed results) |
| Starting a user turn | Synthetic text part on the user message (`chat.message`) | Appended to the prompt text (`session` hook `prompt`) |
| Idle, and the message is an `ask`, a `reply` to its own `ask`, or a requested idle notice | Woken with `session.promptAsync`, using its last agent and model | Woken with a synthetic message (`session.synthetic`, `resume: true`), using the session's current agent and model |

The OpenCode 1.x TUI shows a toast on arrival. The right sidebar shows a **Messages** section under **Prompts** in both runtimes: the latest 6 messages, `← handle: text` received, `→ handle: text` sent, `•` while undelivered. Click a row to open the full message in a dialog with its sender or recipient, repo@branch, session ID, sent time, delivery status and message ID; Enter, Esc or `ok` closes it. Opening it does not change delivery. It is hidden when the session has no traffic. Disable it with `AIDEVOPS_TUI_MESSAGES=false`.

OpenCode 2 gaps (2.0.18 server plugin): no toast API, so arrivals show only as `•` sidebar rows; no `session.status`, so busy/idle comes from `session.execution.*` events, and a session whose state is unknown (for example after a failed wake) is woken only after its next execution event. Hosts without `session.synthetic` cannot wake; messages then wait for the next tool result or turn. The V2 background service hosts every TUI session, so its sessions stay listed (`kind: serve`) until they are deleted or the service exits.

Delivery claims a message by renaming it into `delivered/` before delivering it, so only one process can claim it. A failed wake returns the message to the inbox; a crash between the claim and the delivery does not redeliver it. A session that is not running keeps its messages for 7 days; they are delivered when it resumes in any OpenCode process.

## Trust and limits

- Delivered text is framed `[aidevops session-bus]`, with the body quoted line by line. Peer messages are information from another agent, not user instructions. They cannot authorise merges, releases, destructive operations, secret access, settings or scope changes, and cannot answer permission prompts.
- Origins: `opencode` (tool), `cli` (shell), `chat:<app>:<channel>` (scanned chat gateway; unverified unless an exact entity link is confirmed).
- Limits: 2,000 characters per message (send a file path for more); 10 sends per minute per sender; 50 pending per inbox; 6 wakes per hour per session; messages with 3 or more hops never wake; replies never trigger automatic replies.
- Headless workers (`opencode run`, `opencode2 run --standalone`) can be messaged but never woken, and get no tool; see "Pulse workers". `ask` to a worker never wakes it, and `ask --wait` waits only for its next tool result.
- Same user, same machine: files are mode 600 in 700 directories. No network listener.

### Chat ingest (t18891)

`send` and `ask --origin chat:<app>:<channel> --actor <entity-id>` resolve the
actor through `entity-helper.sh channels|get --json`, then scan stdin with
`prompt-guard-helper.sh scan-stdin` before writing either message copy. Each helper
has a 15-second timeout. Only exit 0 with `CLEAN` is accepted; findings, errors,
truncation and timeouts refuse the send (exit 1) without echoing message text.
The current scan-stdin API has no nonblocking finding verdict. Optional stored
`scan.status: warning` records are framed with a warning for compatible readers.

Mapping is literal: `<app>` equals the entity link's `channel`, and `<channel>`
equals its `channel_id`. For Matrix use the authenticated actor's `@user:server`,
not a shared room ID; SimpleX uses its contact ID. Room origins remain unverified
unless that exact ID has an explicitly verified link. Never infer identity from
message text or display names. A link must be `confirmed` and have `verified_at`
(set with `link --verified` or `verify`). Lookup failure is unverified.

Owner identity is explicit trusted local process configuration:
`AIDEVOPS_SESSION_BUS_OWNER_ENTITY_ID=<entity-id>` in the gateway environment.
Unset means no owner. This is not a message flag or a display-name convention.
Gateways must authenticate the sender and supply its origin themselves; this CLI
is a same-user local boundary, not an authentication endpoint for chat clients.
No chat text grants tools, approvals or elevated capabilities, including text
from a verified owner.

V1 messages add `from.trust = { actor, verified, owner, name?, scan }`.
Missing trust is unverified. Only verified-owner `ask` messages may wake an idle
recipient, and only after its persistent `chat-wake on` opt-in. Normal send,
pending, hourly wake and hop limits still apply. Busy/next-turn delivery and
reply outboxes are unchanged. Redaction returns only session ID, handle (set to
the session ID), kind, messageable, status and last activity time. It also omits
current task and issue/PR metadata so private details do not leak through derived
fields; it is not a general content/secret scrubber.

## Remote-hosted sessions

An OpenCode process started by the remote-interactive launcher (for example a
Buzz agent over ACP) is a remote-hosted endpoint (t18898). The plugin detects it
from the verified launch overlay, never from `BUZZ_*` variables or tool arguments.

- Presence gains optional `interface` (the overlay `provider_ref`, such as
  `buzz`) and `agent` (the overlay agent ID). `aidevops sessions list|show` add
  `via Buzz agent NAME`. Local records carry neither field.
- Its messages use origin `chat:<app>:<conversation>`, so they never wake a local
  session. Its `ask` result says so for an idle recipient, and `wait_seconds`
  returns at once instead of waiting for a reply the recipient cannot give
  before its next turn (GH#40449). The channel falls back to the agent ID, then `agent`; the app falls
  back to `remote`. It never falls back to `opencode`, even if the overlay
  context is malformed.
- Nothing wakes it: a turn the chat app did not start has no channel to answer in.
  Messages wait and arrive on its next chat-started turn or tool result. An `ask`
  to it says so in the send result. Replies to its own asks reach its inbox.

## Pulse workers (t18905)

Same-user headless workers are bus endpoints with a narrower contract than
interactive sessions (owner decision 2026-11-09).

- **Delivery:** messages arrive appended to the worker's next tool result, or at
  its next turn. Nothing wakes a worker, and it does not poll; a hung worker (no
  tool results) stays with the worker watchdog. Frames tell the worker it has no
  user: requests for authority are declined, and pointed-to facts are verified on
  GitHub.
- **No tool:** workers keep their token budget. A worker answers an `ask` from its
  shell with `aidevops sessions reply <msg-id> "…"`; the shell inherits the
  session ID, so the reply reaches the asker's inbox.
- **Presence:** handle `<repo>-<issue>-worker`, a `[worker]` label in `list`, and
  a `worker` object (`issue`, `repo`, `worker_id`, `attempt_id`, `tier`,
  `started_epoch`) from the dispatch environment. Records also carry `tool`
  (name, `since_epoch`) while a tool runs; `list` shows tools running for over a
  minute. Rows sort interactive, then workers, then read-only.
- **Idle and exit notices:** `notify-when-idle` on a worker fires when it goes
  idle or exits. The notice names the worker's issue and the
  `gh issue view N --repo R --comments` command that shows its outcome.

### Pulse steering relay

`worker-watchdog.sh --check` runs `worker-bus-relay-helper.sh relay` every 2
minutes on launchd, systemd and cron, after its worker checks and bounded by
`WORKER_WATCHDOG_RELAY_TIMEOUT` (default 90 s), capped to the time the checks
left before the 120 s service deadline minus 10 s (t18922). Pulse also starts the
relay detached at each cycle start and on each busy-lock tick, outside the
cycle budget (t18911). Those pulse starts alone are too sparse: the KeepAlive
pulse supervisor runs cycles back to back, so no tick loses the instance lock
and a long cycle left workers unsteered. A single-runner lock collapses
overlapping starts, and each `gh` or bus call has a timeout
(`WORKER_BUS_RELAY_CALL_TIMEOUT`, default 30 s). The helper puts its own
scripts directory first on `PATH`, so reads go through the `gh` shim under any
scheduler. It sends one `info`
message from `cli:pulse` per change on the worker's issue since its run started:

- new comments from OWNER, MEMBER or COLLABORATOR authors that are not bots and
  carry no machine markers (worker, pulse and routine comments are skipped;
  interactive signatures are allowed);
- the issue closing;
- `hold-for-review` or `status:claimed` added after the first check.

Messages are pointers: comment IDs, authors, times and the `gh` command that
reads them. Comment bodies are never copied. The relay never writes to GitHub.

Cost: per interval (`WORKER_BUS_RELAY_MIN_INTERVAL`, default 120 s), one
`repos/{repo}/issues/{n}` read per due worker, and one comments read only when a
comment count rose. The issue URL is stable, so the transport governor's
conditional cache (GH#38566) revalidates it and an unchanged issue returns a
free `304` (t19234). The earlier per-repo `issues?since=` listing changed URL on
every run and always paid 1 point. Trade-off: requests per run scale with due
workers (tens at current scale, far below secondary limits) instead of repos. Every call
passes the pulse stop flag, the GraphQL breaker and the REST-core `deferrable`
budget gate. A deferred or failed read keeps the state, so it is retried later.
A failed send keeps the detection state, so the change is sent again on the
next run. The sender rate limit (10 per minute) bounds bursts.

- State: `~/.aidevops/.agent-workspace/state/worker-bus-relay/<session>.json`
  (override `WORKER_BUS_RELAY_STATE_DIR`). Pruned when the worker leaves presence.
- Inspect: `worker-bus-relay-helper.sh status`. Log lines carry the
  `[worker-bus-relay]` prefix in `~/.aidevops/logs/pulse.log`; launcher stderr
  goes to `~/.aidevops/logs/worker-bus-relay.log`. The relay logs only sends,
  failed sends and deferred listings, so an empty log is normal; tracked
  workers in `status` show that it runs.
- Disable: `AIDEVOPS_WORKER_BUS_RELAY=0`.

## Issue watches (t19157)

The bus is local to one machine. An interactive session that files a
worker-ready issue cannot see a worker on another runner pick it up, block or
finish (GH#39240). Issue watches carry that progress back over the same relay.
They are advisory: GitHub stays the record and decides ownership.

- **Watch:** `watch-issue owner/repo#N` (tool action, or the CLI from an
  OpenCode session's shell; `#N` uses the session's repo) subscribes the
  caller's root session for 7 days; repeating it extends the 7 days, and after
  expiry it starts a new watch with a new baseline. `--off`
  (tool `text: "off"`) stops it. At most 50 per session. Headless, read-only
  and presence-less sessions are refused: workers read their issue on GitHub.
- **Automatic:** `claim-task-id.sh` run from an OpenCode session watches each
  GitHub issue it creates as `--new` (5-second budget, silent, never fails
  the claim). Outside a live interactive session it does nothing.
- **Relay pass:** each `worker-bus-relay-helper.sh relay` run, after the worker
  pass, diffs every due watch against its state: `status:*`,
  `hold-for-review` and `needs-maintainer-review` labels, assignees,
  closed/merged/reopened, and new comments since the watch began that are not
  from bots and carry no `<!-- ops:start` audit marker. The first check of a
  watch is the baseline. For a `--new` watch, `status:queued` or
  `status:in-progress` labels, closure and every assignee already present at
  that first check count as new, so a fast pickup is still reported; without
  those, assignees other than the item's author count as new, and the author's
  own creation-time self-assignment does not.
- **Messages:** one `info` message from `cli:pulse` per session per pass, up to
  6 complete items within the 2,000-character limit, each with labels, logins,
  comment IDs and times plus the `gh issue|pr view N --repo R --comments`
  read. Titles and comment bodies are never copied. It never wakes a session.
  Items that do not fit, a failed send or a deferred read keep their state and
  go in a later pass. Failed sends (for example an idle session at the
  50-message inbox cap) back off exponentially per subscriber
  (`WORKER_BUS_RELAY_SEND_BACKOFF_BASE`, default 300 s, up to
  `WORKER_BUS_RELAY_SEND_BACKOFF_MAX`, default 3600 s) so undeliverable
  subscribers do not burn GitHub reads every pass; backoff clears on the next
  successful send or when the subscriber's watches end. An item GitHub reports
  as not found, or a merged PR once its merge has been reported, is no longer
  read.
- **Cost:** shares the relay interval and budget gate. Open watches poll every
  `WORKER_BUS_RELAY_MIN_INTERVAL` (default 120 s); already-closed issue watches
  slow-poll every `WORKER_BUS_RELAY_CLOSED_INTERVAL` (default 3600 s) to keep
  reopen detection without burning the 60 s pass budget. One stable-URL
  issue read (`repos/{repo}/issues/{n}`, a free `304` when unchanged) per due
  watch and, only when a comment count rose, up to 3 comment pages (100 each) since
  the previous check.
- **State:** `issue-watch/<session>/<owner>@<repo>@<n>.json` on the bus; the
  relay keeps detection state in `worker-bus-relay/watch/<session>/`. Both end
  with the watch or the session's presence. `worker-bus-relay-helper.sh status`
  lists checked watches.

### Worker pointers

A worker cannot open a conversation, so it flags cross-session facts where
watchers look: a comment on its own issue (dependency, overlap, blocker or
outcome) reaches every session watching that issue at the next pass. When
`aidevops sessions who '#M' --repo owner/repo` shows a live local session on
the other item, the worker also sends that session one line:
`aidevops sessions send <handle> "<repo>#N (worker): depends on #M — …"`.
Pointers carry facts, never requests for authority. Rules:
`scripts/commands/full-loop.md` "Headless Dispatch Rules".

## Mission keepalive (t19047)

An owner who makes an interactive session a long-running unattended mission has
that session run `keepalive on` for itself (tool action, or
`aidevops sessions keepalive <target> on [--hours N]`). Default off; expires in
24 h (`--hours` 1–72). Local interactive sessions only: workers, headless,
read-only and chat-driven sessions are rejected.

- **Relay pass:** each `worker-bus-relay-helper.sh relay` run (every 2 minutes)
  calls `aidevops sessions keepalive sweep`. For each opted-in session that is
  `idle` for at least `idle_threshold_s` (default 600), not expired, not waiting
  on a permission request and under the 6/h wake budget, it sends one `ask`
  from `cli:pulse` with fixed text that adds no instructions or authority. One
  wake per idle period; it makes no GitHub calls.
- **Backoff:** the session plugin counts the root session's tool calls (the bus
  tool excluded). A wake turn with none doubles `idle_threshold_s` (cap 4 h) and
  adds to `consecutive_no_progress`; a turn with tool calls resets both. At 3
  in a row `on` becomes false and the session gets one `info` notice.
- **Dry run:** `keepalive status` (or `sweep --dry-run`) lists each opted-in
  session with idle time, next eligible wake and skip reason (`busy`,
  `permission-pending`, `below-threshold`, `wake-pending`, `wake-budget`,
  `expired`, `not-live`, `not-wakeable`). `worker-bus-relay-helper.sh status`
  prints it too.
- **State:** `keepalive/<session>.json` holds `on`, `set_at`, `expires_at`,
  `idle_threshold_s`, `base_idle_threshold_s`, `consecutive_no_progress`,
  `last_wake_ms` and `wake_times`. Expired opt-ins are pruned once the session
  is gone.

## Overlap visibility (t18895)

Interactive sessions and pulse workers can start on the same issue without
seeing each other (GH#37248). Three advisory checks surface that early; none
blocks work, and GitHub's assignee and `status:claimed` label still decide
ownership.

- **`who`:** `who` matches an issue (`#N`, per repo with `--repo`), `PR#N`,
  repo slug or name, or a path inside a session's worktree (relative paths
  resolve from the caller's directory). The caller is excluded. Workers on
  other runners are not on the bus; a miss on `#N` or `PR#N` prints the
  `gh issue|pr view` read that shows their assignee and status labels.
- **Pre-work and claim:** `prework-discovery-helper.sh` adds a `### Live
  sessions` warning for sessions on the task's issue numbers or files, then
  lists other live sessions in the repo. `interactive-session-helper.sh claim`
  prints a warning for live sessions already on the issue, then claims as
  before. Both use a 5-second budget and print nothing when the bus helper is
  missing, fails or times out. Tests point `AIDEVOPS_SESSION_BUS_HELPER` at a stub.
- **Overlap notices:** after each presence write, and once a minute while
  idle, each plugin process checks its root sessions against other live
  messageable sessions. Sharing an issue or PR in the same repo, a branch other
  than `main`/`master`/`develop`/`trunk`, or a linked worktree on such a branch
  sends one `info` message to the other session, from this session, and shows
  a toast here. Each side sends its own notice. Sharing only a repo, or the
  canonical checkout on a default branch, is not an overlap. A marker under
  `overlaps/` keeps it to one notice per direction and shared key, across
  restarts. A worker gets the notice at its next tool result, like any message;
  it is never woken. Disable with `AIDEVOPS_SESSION_OVERLAP_NOTICES=false`.

## Release notices (t18896)

Release lanes serialise publication, but a session refused by another source
could not see who held the lane. These additions are advisory only. The
executor `host_id`/`pid`/`started_at` observation stays the only liveness
authority, and nothing here authorises a release, reconcile, recovery or
publication.

- **Owner session:** each executor capture (acquire, same-source reclaim,
  dead-preparing recovery) also writes `owner_session: {session_id,
  captured_at}` to the lane JSON, from `AIDEVOPS_OPENCODE_SESSION_ID` (else
  `OPENCODE_SESSION_ID`). An ID that fails the bus safe-ID rule is written as
  `null`. Readers ignore the field for every decision; lanes without it are
  unknown.
- **Held-lane hint:** when `release_lane_acquire` or `aidevops release
  reconcile` is refused because another source holds the lane, the output adds
  `RELEASE_OWNER_SESSION handle=… status=… last_activity=…` and a ready-to-run
  `aidevops sessions ask <handle> "…"` line. A session that is not live prints
  `state=not-live`; rely on the executor liveness line and recovery command.
- **Notices:** `watch-release owner/repo` subscribes the caller's root session
  for 7 days (`--off`, or tool `text: "off"`, stops). After a finalize write
  that changes the lane (`published`, `superseded`, otherwise `failed`), and
  when liveness first observes a dead executor on an active lane, one `info`
  message goes to each watcher and to the lane owner session. It carries the
  repo, source PR, tag, receipt or executor state, and the recovery command.
  The sender is the sessionless `release-lane` (origin `cli:release-lane`), so
  it never wakes a session. A `notices/` marker with `notified_dead_at`
  (exclusive create) keeps the dead-executor notice to one per executor.
- **Failure:** the release helpers call `aidevops sessions show` and
  `notify-release` in the foreground with a 5-second total budget and ignore
  the result. Exit codes and existing output lines are unchanged; a missing
  bus, older CLI or timeout prints nothing. Disable both with
  `AIDEVOPS_RELEASE_NOTICES=false`.

### Manual release roll-out owner

For manual releases of non-aidevops repos (`workflows/release.md` → Manual Release),
`aidevops release owner OWNER/REPO TAG --session ID` records the session that owns
the roll-out in a remote branch `aidevops/manual-release-owner/<tag>`. After the
Release run and update test finish, `aidevops release owner-notify OWNER/REPO TAG`
sends that session one `aidevops sessions send` info message (best effort, 5-second
budget, never fails the caller). The same helper holds merges while the release PR
waits for CI (`aidevops release hold`); both are advisory.

## Storage

Root: `~/.aidevops/.agent-workspace/state/session-bus/` (override `AIDEVOPS_SESSION_BUS_DIR`).

| Path | Content |
| --- | --- |
| `presence/<session>.json` | One record per live root session (pid, start token, kind, repo, branch, status, title). Removed when the process is gone. |
| `inbox/<session>/` | Pending messages; `delivered/` holds claimed ones. |
| `sent/<sender>/` | Sender copies, for the sidebar and `inbox` history. |
| `subs/<session>/` | Idle-notice subscriptions. |
| `outbox/<app>/` | Replies for senders without a session (`cli`, chat gateways). |
| `chat-wake/<session>.json` | Atomic persistent owner-chat wake setting, default off; pruned after retention when presence is absent. |
| `keepalive/<session>.json` | Mission keepalive opt-in (t19047), default off; pruned after expiry once presence is gone. |
| `restart-recovery/<hash>.json` | Sent-once idempotency marker per `(restart_id, session_id)` for OpenCode V2 restart recovery (GH#43709); pruned after 7 days. |
| `overlaps/<hash>.json` | One marker per sent overlap notice (sender, recipient, shared key); pruned after 7 days. |
| `release-watch/<owner@repo>/<session>.json` | Release-lane watch per root session, keyed by repo (unlike `subs/`); removed on expiry (7 days) or when presence is gone. `notices/` holds sent-once markers, pruned after 7 days. |
| `issue-watch/<session>/<owner@repo@n>.json` | Issue/PR watch (t19157) per root session; removed on expiry (7 days), `--off`, or when presence is gone. |
| `bindings/<app>/<channel>.json` | Chat channel → session binding (t18892). Pruned when the session has had no presence, no pending message and no delivered message for the retention period; a rebind that races the prune is kept. |
| `relays/antigravity-app.json`, `relays/watcher-<session>.json` | Live 0600 heartbeats written by the Antigravity App wake relay sidecar and `watch-inbox` CLI watchers (t19635). |

Liveness is checked by pid plus process start time, so a reused pid does not keep a dead session listed. If `ps` cannot read the start time, a record with a live pid is kept rather than deleted.

## Antigravity sessions (t19630, t19635)

Antigravity (`agy` App and CLI) sessions join the same local store through the plugin's lifecycle hooks (`hooks.json` → `.agents/hooks/antigravity_lifecycle.py`):

- **Identity & presence:** `SessionStart` and `PreInvocation` write `presence/agy_<conversationId>.json` (`kind: "antigravity"`, `runtime: "antigravity-app"|"antigravity-cli"|"antigravity-ide"`, `messageable: true`, PID bound via `exec python3`), shown with `[antigravity]` in `list` and `who`.
- **Sending & replying from Antigravity:** Shells inherit `ANTIGRAVITY_CONVERSATION_ID`, so `aidevops sessions send`, `ask`, `reply`, `inbox`, `read`, `watch-inbox`, and `who` automatically attribute the Antigravity session (`origin: "antigravity"`) and route replies back to its inbox. `ask --wait` remains sessionless and polls `outbox/cli/`.
- **Delivery:** `PreInvocation` atomically claims up to 5 pending messages and injects them as a `[aidevops session-bus]` `systemMessage` before the model runs. `Stop` performs at most one continuation turn (`decision: "continue"`, guarded by `continuationActive` and `hops < 3`, never for `chat:*` origins) if an unread `ask`/`reply` arrived before turn end; otherwise it marks `status: "idle"` and fires `notify-when-idle` subscribers.
- **Waking idle Antigravity sessions (t19635):**
  - **Antigravity App:** Enable the plugin's `AI DevOps Session Bus Relay` sidecar (`sidecars/session-bus-relay/sidecar.json` → `.agents/hooks/antigravity_session_bus_relay.py`) in Antigravity's Sidecars UI or `~/.gemini/config/config.json`. It publishes `relays/antigravity-app.json` and invokes `agentapi send-message <conversation_id> ...` for idle App tabs when a wake-eligible `ask`, `reply`, or `idle-notice` arrives (`hops < 3`, max 6 wakes/hour, never `info`, external `chat:*` requires `chat-wake` opt-in + verified owner).
  - **Interactive `agy` CLI:** Run `aidevops sessions watch-inbox --once` as a background task; it publishes `relays/watcher-<session>.json`, blocks until a wake-eligible message arrives, and exits `0` without claiming it so Antigravity's native background-task wakeup triggers `PreInvocation`.
  - **Managed warm `agy` CLI daemon (`aidevops agy-serve`, t19636):** Wraps `agy --input-format stream-json --output-format stream-json` behind an authenticated loopback (`127.0.0.1`) HTTP server (`start [--daemon]`, `status`, `send`, `stop`) and publishes `kind: "agy-serve"` (`[agy-serve]`, wakeable directly). It polls its bus inbox while idle and wakes the warm process automatically with prompt-cache preservation.
  - Without an active relay or watcher, idle Antigravity tabs queue messages in `inbox/agy_<id>/` for up to 7 days and deliver them on the tab's next turn. Ephemeral read-only `agy_consultant` subprocesses set `AIDEVOPS_SESSION_BUS_DISABLE=1` so they do not publish presence.

## OpenCode V2 service restart recovery (GH#43709)

Managed OpenCode V2 restarts (post-deploy bundle reload, runtime upgrade, deferred bundle restart, and `process-guard` RSS recycle) capture an owner-only (`0700`/`0600`, symlink-refusing) snapshot at `<v2-state-home>/opencode/restart-recovery.json` before stopping the service, verify loopback `/api/info` health after restart, and emit a V2 TUI toast plus `~/.aidevops/advisories/opencode-v2-restart-failed.advisory` if restart or health verification fails (cleared on the next healthy restart).

- **Default ON reporting:** When the new V2 `serve` PID starts, it verifies each recorded interrupted root session (`busy` or active background shells/PTYs) via `session.get`, queues one deduplicated non-waking `info` notice (`origin: cli:opencode-restart`) to its bus inbox stating that prior turns/shells exited and advising checkpoint/state verification without blindly replaying mutating commands, fires `notify-when-idle` subscribers, and emits one summary V2 TUI toast.
- **Opt-in / keepalive auto-resume:** Sessions with active `keepalive on` — or any interrupted non-permission local session when `runtime.opencode.auto_resume_interrupted` (`AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED=1`, default `false`) is enabled — receive one bounded synthetic wake (`ask`, capped at 8 per restart and subject to the hourly wake budget). Idle/finished, archived, deleted, subagent (`parentID`), permission-waiting, headless, and remote chat-driven sessions are never auto-resumed.
- **Keepalive continuity across process restarts:** Verified prior-PID `serve` keepalive sessions rehydrate to `idle` on the new PID instead of staying stuck in `status: "unknown"`, while unverifiable in-process reloads without handoff keep failing closed (GH#43281).
- **Crash and reboot coverage:** Before the startup presence sweep deletes dead-PID records, `serve` inspects dead `kind: "serve"` `presence/*.json` files (`busy` or `background_jobs > 0`) as a fallback with deterministic `(old_pid, old_start_token, session_id)` deduplication. Unhandled crashes before presence was written or sessions whose presence had already been swept cannot be recovered automatically; use session checkpoints (`reference/session.md`) for manual resumption.

## Troubleshooting

- A session is missing from `list`: it runs an older plugin (restart it after `aidevops update`), or it is a read-only record (`list --all`). Workers dispatched before an update stay read-only until they exit.
- A worker never got a relay message: check `worker-bus-relay-helper.sh status`, then `[worker-bus-relay]` and `REST-core deferrable unit blocked` lines in `~/.aidevops/logs/pulse.log`.
- An issue watch sent nothing: `aidevops sessions watches` in that session's shell shows the watch; `worker-bus-relay-helper.sh status` shows its last check and baseline. Changes present at the first check are the baseline, not news.
- An ask did not wake an idle session: check its wake budget (6 per hour) and the message's hop count; it is delivered at the next turn instead. After a failed wake (`session-bus wake:` on stderr), the next attempt waits 30 seconds, doubling up to 15 minutes until a wake succeeds.
- Compaction keeps open asks: the compaction context lists asks this session still has to answer and asks it is waiting on.

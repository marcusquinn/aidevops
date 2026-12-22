<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Secret Handling Reference

Rules for preventing credential exposure in AI agent sessions. Extracted from `AGENTS.md` "Security Rules".

**Trigger rules in AGENTS.md:** NEVER expose credentials in output/logs. Treat command output as transcript-visible. Full rules: `reference/secret-handling.md`.

---

## Reusing purpose-scoped tokens

Prefer reusable, purpose-scoped tokens whose resource access and permissions
can be edited in place (for example, GitHub fine-grained PATs) over one-off
tokens per repository. Use one token per owner and purpose, select only the
repositories needing that purpose, and extend that list when adding a repo.
Keep least privilege by purpose: release and sync tokens stay separate with
their own minimum permissions; never select all repositories or add unrelated
permissions for convenience. Store each value once in gopass with
`aidevops secret set NAME`, then distribute it through
`aidevops secret NAME -- cmd` without printing it (pipe to `gh secret set` via
stdin, not a value-bearing argument). Editing access preserves the value;
regenerating a lost value revokes the old one, so update every repository copy.
Use distinct local secret names for different owners rather than overwriting
another owner's stored token; repository secret names remain unchanged.
Reuse increases the impact of a leak to all selected repositories. Retain
per-repository tokens when policy requires stronger isolation, or the platform
cannot scope one token to an explicit repository set.

## Migrating plaintext credentials safely

### Optional systemd-creds storage

On Linux with systemd 259 or newer, opt in per secret using
`aidevops secret set NAME --backend systemd-creds`. Input remains hidden or is
read from stdin/`--from-file`; never supply a value in argv or AI chat.
The backend requires both `--user` (introduced in 256) and `--refuse-null`
(introduced in 259). Older versions and macOS retain existing behavior; an
explicit request for an unavailable backend fails without writing plaintext.

Credentials are user-scoped, host-key encrypted, authenticated and stored in
`~/.config/aidevops/creds/NAME.cred` (directory 700, files 600). Writes encrypt
from stdin, decrypt-compare in memory, and atomically replace only ciphertext.
The first version deliberately uses `--with-key=host`, not automatic TPM
selection or null-key encryption; TPM provisioning and NixOS packaging remain
outside this feature. Host-key access may require administrator provisioning
of systemd's host key and authorization. Operations disable password prompts
and have timeouts; they never silently downgrade to plaintext.

Reads prefer a listed gopass entry, then a present encrypted credential, then
`credentials.sh`. An unreadable encrypted credential fails closed, including
when systemd-creds is unavailable; `check` returns 3 without output. Existing
encrypted names keep their backend on ordinary `set` unless gopass owns the
same name. An explicit encrypted write does not remove a higher-priority
gopass entry: reconcile that entry before expecting the new value to resolve.
`list` and `inventory` discover names without decrypting; guarded `rm` removes
the encrypted copy as well as the existing backends and performs read-back.

The helper decrypts on demand rather than changing user unit configuration.
Headless `systemd-run --user` workers use the same resolver as interactive
commands. Subprocess injection uses an owned tmpfs runtime directory when
encrypted entries exist and refuses persistent temporary storage. Values still
exist in process memory, subprocess environments and the runtime tmpfs; disable
unencrypted swap and restrict core dumps if the host policy requires protection
against those copies. This is not protection against root or same-user process
compromise. A copied credential alone is not portable: user-scoped encryption
binds the host key, machine identity, username and numeric UID. Copying the host
key and all identity material can defeat that protection. Host-key loss or
identity changes can make secrets unrecoverable; retain an independently secured
recovery source and protect host-key backups separately from ciphertext backups.

`aidevops secret import-credentials --to systemd-creds` imports eligible unique
literal secret exports from the active plaintext store, using the existing
strict parser. It skips existing encrypted names, verifies each new encrypted
value, and always retains the source. It does not automatically migrate gopass
or prune plaintext. Existing `prune-plaintext` remains gopass-only; do not use
it as verification of this backend. After migrating callers and checking names
through the resolver, retire retained sources through the operator's normal
secure secret-management process, accounting for backups and snapshots.

`aidevops secret import-credentials` imports **only the active tenant's store**
(or the single `credentials.sh`) into the flat `aidevops/NAME` namespace used
by `check`, `get` and subprocess injection. Other tenants are not merged into
that shared namespace. Existing entries are never overwritten: the report
distinguishes value-equal entries from differing/unreadable entries without
printing values. Earlier `aidevops/tenants/TENANT/NAME` imports are not resolver
entries; reimport from retained plaintext and reconcile conflicts privately.

Import and pruning accept private, owned, regular non-symlink files and simple
literal exports only. Names ending in `_KEY`, `_TOKEN`, `_SECRET`, `_PASSWORD`,
`_PASS`, `_CREDENTIAL` or `_CREDENTIALS` (or those words alone) are candidates.
Other names are retained as configuration, including
`AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST`, `AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST`,
`GCP_PROJECT_ID` and `GCP_SA_KEY_FILE`.
Duplicate assignments and placeholders are kept. Files containing shell
expressions, single-quoted values, multiline values, heredocs or any syntax
other than comments, blank lines and simple literal exports are rejected as a
whole before any migration writes. This prevents mistaking text inside a
multiline value for a top-level export; reconcile such files privately.

**Import does not replace shell environment loading.** Shell startup files and
env-only helpers that source `credentials.sh` do not automatically read gopass.
Before removing plaintext, change those callers to run through
`aidevops secret NAME -- cmd` (or `aidevops secret run cmd`). Prefer explicit names
to minimize injected credentials. Existing shells may still hold old exported
values; restart them after changing the callers. Never print secrets to verify.

Preview the separate, opt-in removal step:

```bash
aidevops secret prune-plaintext --dry-run
aidevops secret prune-plaintext
aidevops secret check NAME
```

Pruning removes an eligible active-store export only when the flat gopass entry
is readable, has exactly the same complete value (trailing newlines follow the
injection contract), and `secret check NAME` succeeds. Missing, locked, differing
or ambiguous entries are kept. The rewrite is atomic, uses the credential writer
lock, preserves other lines and creates a mode-600 result; it does not create
another plaintext backup. Neither operation sources the credential file.

`secret status` and `secret drift` warn about `credentials.sh.bak-*` in the main
configuration directory and tenant stores, including unsafe permissions. Drift
warnings go to stderr, preserving `--json` output. These backups are
not removed by pruning. Review and restrict/delete them under your local
secure-deletion policy; ordinary removal cannot erase snapshots or SSD copies.

## Retiring a credential

```bash
aidevops secret rm NAME [NAME...] [--yes]   # aliases: remove, delete
```

Use this instead of raw `gopass rm`: `gopass rm -f a b` treats `b` as a field of
`a` and deletes nothing. Every name must be stored directly (an alias or
provider default is refused; remove its source by name) or nothing is deleted.
The command warns about registry records and `dependents` references, asks for
confirmation (`--yes` for non-interactive use, which also removes the registry
record), runs one `gopass rm -f` per name, removes single-line exports from the
active-tenant plaintext store only, then reads back with `secret check`. Exit is
non-zero if a name is still resolvable (for example from another tenant file).
Output is names only. Revoke the credential at the provider separately.

---

## Storing multi-line secrets

Run secret setup in your own terminal, never paste secret values into AI chat.
The hidden `aidevops secret set NAME` prompt accepts **one line only**. For PEM
keys, JSON service-account credentials, or other multi-line values, initialize
encrypted storage with `aidevops secret init`, then use:

```bash
chmod 600 /secure/path/app.pem
aidevops secret set APP_KEY --from-file /secure/path/app.pem
```

`--from-file` requires a readable regular file, refuses symlinks and any
group/other permissions, and validates the opened descriptor before reading.
Alternatively, full redirected/piped stdin is accepted, for example
`aidevops secret set APP_KEY < /secure/path/app.pem` in your terminal.
Embedded newlines are preserved; trailing newlines are trimmed consistently
with environment injection. NUL bytes are rejected. PEM keys remain valid
without their final newline. The plaintext `credentials.sh` fallback refuses
multi-line input without changing existing credentials; use gopass instead.
It also refuses dollar signs and backticks, which its line-oriented readers
cannot safely round-trip as literal shell data.

Verify without printing the key:

```bash
aidevops secret APP_KEY -- sh -c 'printf "%s\n" "$APP_KEY" | openssl pkey -noout -check'
```

After successful storage and verification, delete the source file using your
local secure-deletion policy (ordinary removal does not guarantee erasure on
SSDs, snapshots or backups). A detected multi-line terminal paste is silently
drained and rejected, never stored as a first-line fragment. The drain waits
for a short quiet interval; it cannot protect arbitrary delayed input, so
always use file/stdin input for multi-line secrets. If a key was previously
pasted into the shell or appears in scrollback/history, revoke and replace it.

---

## Headless runner GPG availability

`aidevops secret check NAME` is status-only: exit 0 means readable, 1 means
missing (or empty plaintext), 3 means a gopass-owned entry is unreadable
or empty, and 5 means the non-interactive read timed out. It never prints values or decryption errors. The runner capability
log reports `reason=secret_missing name=NAME`, `secret_unreadable`,
`check_timeout`, or `probe_failed path=...` without secret material.

Gopass is authoritative for names it owns: failed decryption **does not** fall
back to `credentials.sh`. Deferrals state `store=gopass fallback=disabled`.
A locked agent is the common cause, but an unreadable entry can also mean
corruption or missing decryption keys. Headless decryption uses
`AIDEVOPS_SECRET_READ_TIMEOUT_SECONDS` (default 12, clamped 1–55 seconds).
Scoped injection (`aidevops secret NAME... -- command`) retries a timed-out
headless read once with twice that bound, still capped at 55 seconds per attempt
(at most 110 seconds of read waits). If both attempts time out, it exits 5 without
running the child and reports `secret NAME read timed out after Ns (load L);
transient, retry later`, where N is the final attempt's bound. A non-zero gopass
exit is not retried and retains the locked/missing diagnostic and exit 1.
`secret check` keeps its single-attempt bound.
The outer capability watchdog defaults to 15 seconds and also reports
`check_timeout` when the whole command, including store listing, exceeds its limit.
Pulse emits one `runner_health: gpg store locked or entry unreadable` line
for each fresh unreadable result and skips subsequent secret-gated checks until
the cache expires; ungated
candidates can still run. `runner_capability_health secret_gated_deferred=N`
records the running count of rejected gate calls, not a final candidate total.
`AIDEVOPS_RUNNER_CAPABILITY_UNREADABLE_TTL_SECONDS` sets the cache lifetime
(default 120 seconds). An expired entry is rechecked under the exclusive lock;
timeouts are not cached. Cycle state contains only names/counts/timestamps in a mode-600 file under the runner's
workspace temp directory, with an exclusive lock shared across watchdog
subshells and concurrent candidates. Old cycle metadata expires after a day.
An unlocked store is retried after expiry without restarting pulse.

Within one pulse cycle, a name that passed `secret check` is reused by later
candidates and gates for `AIDEVOPS_RUNNER_CAPABILITY_READABLE_TTL_SECONDS`
(default 300, clamped 0–1800; 0 disables). Without this cache, parallel
candidates re-decrypted the same names and timed out under gpg-agent contention.
Only readability is reused: requirements, rejections and missing names are still
checked every time, and a fresh unreadable result clears the readable cache.
Reuse logs `runner_capability_secret_cache reused=N checked=M`.
The host cache is single-flight: waiters hold for the decrypt timeout plus 5 s
before checking themselves, and a transient `check_timeout`/`check_failed` never
evicts a fresh positive entry; only `secret_missing`/`secret_unreadable` do. On a
runner whose dispatch rounds run long, raise the TTL toward the 1800 s cap.

For unattended runners, provision the agent unlock outside AI chat. Set both
`default-cache-ttl` and `max-cache-ttl` in the operator's `gpg-agent.conf` long
enough for the intended unattended window, reload with `gpg-connect-agent
reloadagent /bye`, then perform one interactive unlock after every agent
restart. Reloading or connecting alone does **not** unlock a key. Finite cache
TTLs expire: renew the unlock before expiry rather than assuming an unlimited
cache. Longer TTLs increase the period a compromised runner can decrypt data;
choose them according to the runner's security policy, not automatically.

Alternatively, use a securely stored `credentials.sh` entry (mode 600) and
remove the corresponding gopass entry through the operator's normal secret
management process. Adding plaintext while retaining the gopass entry cannot
repair a locked-store deferral. Never put passphrases or secret values in
logs, issue bodies, command arguments, or transcripts.

---

## 8.1 Session Transcript Exposure (t1457)

**Threat:** AI tool inputs and outputs are captured in session transcripts and may be sent to a remote model provider.

- Treat command input + stdout/stderr as transcript-visible. If printing it would leak a secret in chat, it leaks in tool output too.
- When giving secret setup instructions, start with: `WARNING: Never paste secret values into AI chat. Run the command in your terminal and enter the value at the hidden prompt.`
- Prefer secret-safe patterns: key-name listings, masked previews, one-way fingerprints, exit-code checks.
- Avoid writing raw secrets to temp files (e.g., `/tmp/*.json`); prefer in-memory piping. If unavoidable, clean up immediately.
- If a command can expose secrets and no safe alternative exists, do not run it via AI tools — instruct the user to run it locally.

---

## 8.2 Never Run Commands That Print Secret Values (t2846)

**Threat:** Agent runs commands whose output contains secret values, exposing credentials in the transcript. Once a secret appears in conversation, it must be rotated.

**Incident:** ILDS t006 — Zoho OAuth credentials exposed via `gopass show`, required rotation.

- NEVER run, suggest, or output any command whose stdout/stderr would contain secret values. Principle, not a blocklist — apply judgment to ANY command that could print credentials. Common violations:
  - `gopass show <secret>`, `pass show`, `op read` (password managers)
  - `cat .env`, `cat credentials.sh`, `cat dump.pm2`, `cat */secrets.*`
  - `echo $SECRET_NAME`, `printenv SECRET_NAME`, `env | grep KEY`
  - `pm2 env <app>` (dumps all env vars unfiltered)
  - `docker inspect <container>` (includes env vars), `docker exec ... env`
  - `kubectl get secret -o yaml`, `kubectl exec ... env`
  - `systemctl show <service> --property=Environment`
  - Python/Node/Ruby one-liners parsing credential files (e.g., `python3 -c "import json; print(json.load(open('.env')))"`)
  - `heroku config`, `vercel env pull`, `fly secrets list` (with values)
  - `gcloud services api-keys create` (key string in the stderr operation result and in gcloud log files; safe flow: `services/hosting/google-cloud.md`)
  - `grep`/`rg` that may display secret values; allow only when patterns guarantee values are not printed
- When debugging env var issues, show key NAMES only, never values:
  - SAFE: `pm2 show <app> --json | jq -r '.[0].pm2_env | keys_unsorted[]'`
  - SAFE: `printenv | cut -d= -f1 | sort`
  - SAFE: `grep -oP '^[A-Z_]+(?==)' .env`
  - SAFE: `docker inspect <container> --format '{{range .Config.Env}}{{println .}}{{end}}' | cut -d= -f1`
  - UNSAFE: anything that prints the right side of `KEY=VALUE`
- For credential lookups, pre-stage the command for the user's terminal:
  - "Run this in your terminal (not here): `gopass show <path>`"
  - "Paste the value directly into the config file / environment, not into this conversation"
  - NEVER say "show me the output" or "paste the result here" for credential commands
- When a user pastes a credential value (API key, token, password, OAuth secret, connection string) into conversation:
  - Immediately warn: "That looks like a credential. Conversation transcripts are stored on disk — treat this value as compromised. Rotate it and store the new value via `aidevops secret set NAME` in your terminal."
  - Do NOT repeat, echo, or reference the pasted value in your response
  - Continue with a placeholder like `<YOUR_API_KEY>` instead

### Layered secret-read and egress controls (GH#22368)

Secret protection is deliberately layered so one missed path does not expose raw material:

1. **Pre-read deny:** OpenCode file-read and search tools (`read`, `glob`, `grep`, `list`) are blocked by `quality-hooks-secret-read.mjs`; Claude Code (`Read|Glob|Grep|LS|NotebookRead`) and Antigravity read/search tools are blocked by `secret_file_read_guard.py`. Obvious secret paths include private SSH key names, `.pem`, `.key`, `.env`, credentials files, host runtime/credential configs, cloud/kube credential stores, and password-manager exports. Public key files ending `.pub` remain allowed.
2. **Command guard:** `command-policy-helper.py` (`command_policy_secret_read.py`) blocks shell commands across OpenCode (V1 `bash` and V2 `shell`), Claude Code, Antigravity, Codex, `aidevops_bounded_operation`, and `sandbox-exec-helper.sh` when parsed argv targets credential-store paths, secret files, password-manager value reads (non-metadata `gopass`/`pass` invocations, `op read`), or unscoped/sensitive environment variable prints (`printenv`). `sandbox-exec-helper.sh` retains an operator-only `--allow-secret-io` CLI override for explicitly approved local operations.
3. **Transcript scrub:** `credential-transcript-scrub.py` and `quality-hooks-output-scrub.mjs` redact known token prefixes, sensitive key/value assignments, and PEM/private-key blocks if upstream prevention misses a result.
4. **GitHub egress guard:** the `gh` PATH shim scans issue/PR/comment body text and body files before writes to public repositories, blocking private-key material and credential-token patterns.
5. **Pre-push guard:** `privacy-guard-pre-push.sh` blocks public pushes that introduce synthetic or real private-key material. Tests must use synthetic fixtures only; never read or commit real credential files.

**Security boundary (not an OS sandbox):** Pre-read and command-policy secret guards are defense-in-depth tool-boundary checks over tool arguments and parsed argv, not an OS-level filesystem sandbox. Commands that read files indirectly (for example, through a separately written script, compiled binary, or runtime not subject to hook inspection) or exfiltrate non-standard formats can only be contained by OS-level isolation such as Seatbelt, containers, or VM boundaries.

---

## 8.3 Secret as Command Argument Exposure (t4939)

**Threat:** A secret passed as a command argument can appear in error messages, `ps` output, and logs — even when the command's intent is safe.

**Incident:** qs-agency migration — WEBHOOK_SECRET interpolated into `wp db query` SQL argument; WP-CLI printed the full argument on parse failure. Required immediate rotation.

- ALWAYS pass secrets as environment variables, NEVER as command arguments:
  - UNSAFE: `SECRET=$(gopass show -o name) cmd "INSERT INTO t VALUES ('$SECRET')"` — `cmd` failure may print the argument
  - UNSAFE: `curl -H "Authorization: Bearer $TOKEN" ...` — `ps` shows full command line; error output may echo headers
  - UNSAFE: `mysql -p"$PASSWORD" dbname` — password visible in process list
  - SAFE: `SECRET=$(gopass show -o name) MY_SECRET="$SECRET" cmd` — subprocess reads via `getenv("MY_SECRET")`; error handlers never print env vars
  - SAFE: `aidevops secret NAME -- cmd` — injects as env var with automatic output redaction; stdout and stderr stay separate streams (each redacted) and stdin is inherited, so it is a transparent launcher for stdio MCP servers in `mcp.<name>.command` entries (GH#35896)
  - SAFE: `SSH_AUTH_SOCK=... ssh ...` — env-based auth, no secret in argv
  - Subprocess must read value from environment (`getenv()` in C/PHP, `process.env` in Node, `os.environ` in Python, `ENV[]` in Ruby), not from `$1`/`argv`.
  - Last resort (program only accepts args): write secret to `mktemp` file (`chmod 0600`), pass the path, clean up via `trap EXIT`.
  - SSH/remote: `ssh host "ENV_VAR='value' command"` or `ssh -o SendEnv=VAR` with server-side `AcceptEnv`.

### Post-Execution Secret Detection (t4939, layer 2)

After any Bash command referencing a credential variable (`gopass`, `$*_SECRET`, `$*_TOKEN`, `$*_KEY`, `$*_PASSWORD`), verify the output doesn't contain the secret before presenting it.

- If the command failed (non-zero exit) and the secret was passed as an argument (violating 8.3), assume the output is contaminated — do not present it. Flag for immediate credential rotation.
- Judgment call, not a regex check. Assess whether output contains credential material (long base64 strings, API key patterns, JSON with auth fields).

---

## 8.4 Application Config Contains Embedded Credentials (t4954)

**Threat:** Application config tables store authenticated callback URLs with secrets as query parameters (e.g., `?secret=<value>`). A `SELECT *` returns embedded credentials — even without referencing any credential variable. Sections 8.3 and post-execution detection don't catch this.

**Incident:** FluentForms webhook config queried via `wp db query`; output contained `request_url` with `?secret=<value>`. Required immediate rotation.

- When querying application config, NEVER fetch raw record values with `SELECT *` or unfiltered column reads. Query schema/keys first, then extract only non-credential fields:
  - UNSAFE: `wp db query "SELECT value FROM wp_fluentform_form_meta WHERE meta_key='fluentform_webhook_feed'"` — returns full JSON including `request_url` with embedded `?secret=<value>`
  - UNSAFE: `SELECT * FROM wp_options WHERE option_name LIKE '%webhook%'` — option values often contain authenticated URLs
  - UNSAFE: `wp option get <integration_config>` — raw JSON dump may contain OAuth tokens, API keys, or signed URLs
  - SAFE: `wp db query "SELECT meta_key FROM wp_fluentform_form_meta WHERE form_id=1"` — schema/key discovery only
  - SAFE: `wp eval 'echo json_encode(array_keys(json_decode(get_option("webhook_config"), true)));'` — key names only
  - SAFE: `wp db query "SELECT name, status, form_id FROM wp_fluentform_form_meta WHERE ..."` — specific non-secret columns
  - SAFE: pipe raw output through `jq 'del(.request_url, .secret, .token, .api_key)'` to strip credential fields before display
- URLs in config records frequently contain embedded secrets (`?secret=`, `?token=`, `?key=`, `?api_key=`, `?password=`). Treat any URL field in application config as potentially containing credentials.
- Applies broadly: WordPress options/meta, Stripe webhook endpoints, Zapier/Make.com integration configs, OAuth redirect URIs with state tokens, any SaaS callback URL stored in a database.
- When investigating webhook or integration issues, describe the config structure (field names, record count, status) without exposing field values. If a specific URL is needed for debugging, ask the user to check it in their admin UI.

---

## 8.5 Private Repository and Local Path References (t3468)

**Threat:** Public code, issues, PR bodies, comments, or reviews can leak private repository names, bare private repo basenames, or local filesystem paths even when no credential value is present.

- Use placeholders in public surfaces: `<webapp>`, `[private-repo]`, `[local-path]`, "a managed private repo", or "cross-repo project".
- Deterministic guard locations:
  - `.agents/scripts/privacy-guard-helper.sh` centralizes detection for full private slugs, bare private basenames, built-in local path patterns, and configured private path patterns.
  - `.agents/scripts/gh` scans public-target issue/PR create/edit/comment/review bodies and supported `gh api` REST write fields before they reach GitHub.
  - `.agents/hooks/privacy-guard-pre-push.sh` scans public-repo pushes across the configured diff surface; aidevops defaults to full-repo scanning.
- Extra private slugs: `~/.aidevops/configs/privacy-guard-extra-slugs.txt` (one slug per line).
- Extra local/private path regexes: `~/.aidevops/configs/privacy-guard-private-path-patterns.txt` (one POSIX ERE per line). Matches are reported as `[configured-private-path]` so the raw path is not repeated.
- Private target repos fail open/allowed: internal work should not be blocked just because it references its own private name.
- Bypasses are explicit and auditable: `AIDEVOPS_GH_PRIVACY_BYPASS=1` for gh writes; `PRIVACY_GUARD_DISABLE=1` or `git push --no-verify` for pre-push.

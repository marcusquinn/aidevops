<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->
# OpenCode Desktop companion

For the local managed OpenCode 2.6.6 service on macOS or Linux (GUI contract 1.22).
Setup supplies the GUI alongside the existing V2 plugin. In **Settings → Extensions →
Plugins**, review and enable **AI DevOps**. It requests process access to invoke
the installed `aidevops` command. Changed plugin files can require approval again.
The controls are optional; disabling the GUI does not uninstall the server plugin.
Keep `aidevops` and `agy` on the Desktop login PATH. Check `aidevops opencode-desktop
companion --help` if a local helper is unavailable.

Open **AIDevOps** (`>_` icon) above **New session** in Sessions mode.
The menu groups **Projects**, **Antigravity**, **Pulse**, **Secrets**, **This device** and
**Preferences**. Projects opens a picker even without a session. Antigravity
and Pulse need an open session for their workspace and history.

## Secrets

Open **AIDevOps → Secrets** on the local server. Choose **New secret**, enter
an uppercase name, then enter the single-line value in the **masked** prompt.
The plugin passes the value to `aidevops secret create NAME` via stdin, not
chat, the clipboard or command arguments. Creation requires an initialised
gopass store and jq. It refuses existing names and does not fall back to a file.

In a local session, **Save Secret** appears above the composer when the latest
completed assistant reply suggests a name such as `SERVICE_API_KEY` in backticks
or `aidevops secret set SERVICE_API_KEY`. You can also choose **Save Secret**
from an assistant message’s menu, including older or shortened replies. Review
or edit the suggested name (blank if ambiguous), then choose **Next** for the
masked prompt. No suggested command is run. Never paste the value into chat.

Choose **Show secrets** to load names only. Scroll continuously: Desktop renders
rows as they come into view. Filter across the full list by name or use **Hide**
to clear the list. **Copy update command** still lets you replace an existing
value in a private terminal. Check `aidevops secret status` first: `set` can
use plaintext fallback. **Delete** asks for confirmation with the exact name
before `aidevops secret rm NAME --yes` removes stored copies, including the
active credentials file entry and any registry record. Check consumers first
with `aidevops secret dependents NAME`. Revoke access separately at the provider.
The companion does not enable pairing or sync.

## This device

Open **AIDevOps → This device** or **Settings → AI DevOps · This device** on
the local server. Choose **Show projects** to search eligible registered roots.
Review and confirm changes to maintenance or Pulse. Disabling maintenance also
disables Pulse; turning maintenance back on does not re-enable Pulse.

## Preferences

In **Settings → AI DevOps**, review Workflow or Experimental independently. Send
the draft in a local Desktop session. The agent compares live preferences against
the 2.6.6 defaults via `aidevops_desktop_profile` and asks before applying a
merge patch through `rune.settings_set`. Workflow includes hiding sessions
forever instead of asking, AMOLED, project grouping, row actions, agent alerts,
file-manager links, code wrapping and OpenMono for the interface in place of
stock Inter. Custom fonts, code and terminal fonts, and terminal placement
stay unchanged. Side is the native default. Older restore points can still
undo a previously applied Bottom placement. Experiments can change.
An audit is also a drift check. Restore affects only originally changed keys
still at the recommended value. After read-back, `record` saves only verified key names
under `~/.aidevops/desktop-profiles/2.6.6/`. Preserve the original restore point
before starting another profile on a different baseline. No permission grants,
shortcuts, local paths or remote credentials belong in a preset.

## Projects and servers

Use `/projects` in a session to search registered Git roots and open a draft
without creating hundreds of sessions. Add `opencode_pin: true` to a repo
entry for priority or `opencode_color` with a native palette name. The companion
rail shows Tabby's generated hue; the native avatar uses its nearest supported
colour. `aidevops opencode-desktop companion colours` previews missing colours;
append `--apply` to fill them. Existing images and colours are never intentionally
replaced. Refresh after adding a repo or opening one for the first time.

The companion identifies the local device by macOS ComputerName, falling back
to LocalHostName or the OS hostname. It does not rename the OS or create
duplicate servers. Native group rails and the built-in server name belong to
OpenCode ([group colours](https://github.com/anomalyco/opencode/issues/73090),
[local server naming](https://github.com/anomalyco/opencode/issues/73577)).
Compare `aidevops opencode service status` with `opencode2 service status` before
forgetting a legacy V1 HTTP bookmark. Removing a saved connection is not the
same as uninstalling the plugin or stopping the legacy service.

## Antigravity

Sign in through the official CLI. Check Antigravity's data collection preference
before use. `/agy` starts no inference until you open a conversation and send
text. `/quotas` checks the lower remaining allowance across windows for each
pool. The companion uses `agy acp` with telemetry disabled, the CLI sandbox and
default customisations disabled. Google still processes your submitted data;
this is not zero retention. Never paste protected material. Only send explicitly
chosen excerpts, not entire conversations. The agent uses a separate working
folder, not a file-access security boundary. No direct Ultra provider fallback.

Choose a Gemini model and effort by cycling the controls. Deny tool requests
or approve once; disconnect to stop the process. The panel remembers up to six
conversation IDs per session. Resume loads history from Antigravity, not an
OpenCode transcript copy. Local-only and protected workspaces are not supported.

## Pulse and Automations

`/pulse` lists eligible routines from the current registered Pulse repo. **Run**
uses the normal one-shot Pulse guard and does not consume a scheduled slot.
**Sync receipt** registers a shell automation against the current session for
supported daily, weekly, monthly or cron schedules. It samples the last known
Pulse result; it does not launch the routine, so it can report the previous
run if the current run has not finished. Refresh to detect schedule differences,
then sync again to update. Pause/resume only affect the receipt. Edit schedules
and enablement in the [routine registry](../../reference/routines.md); remove
obsolete receipt jobs explicitly from Automations. No bulk migration or deletion.
The experimental API must permit the shell action. Do not relax permissions to
make it work. Use the CLI for diagnostics:

```bash
aidevops opencode-desktop companion routines "$PWD"
aidevops opencode-desktop companion sync "$PWD" r001 --session "$OPENCODE_SESSION_ID"
```

The second command only previews. Use `--apply` to confirm a reviewed change.

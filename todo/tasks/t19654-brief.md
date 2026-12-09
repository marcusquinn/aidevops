## What

Optionally join the chat agent to the deployment's group channels automatically, so people can @mention it in new channels without an admin adding it by hand. Add a profile option, for example `autoJoin: {"groups": ["Team"], "exclude": ["<token>"]}`. On each reconcile pass, add the agent user to every group conversation (Talk room type 2) whose participants are all members of the listed Nextcloud groups (directly or through a group participant), skipping excluded tokens and one-to-one rooms. Never join rooms with guests or federated participants.

## Why

Observed in a deployment: the agent answered only in channels it had been explicitly added to. A maintainer could not @mention it in the general team channel until an admin ran `occ talk:room:add --user <agent> <token>` for each of five existing channels. Talk only offers mentions of room members. New channels created later will hit the same gap.

## How

Talk lets a user join only rooms it can see, so the agent cannot self-join private group rooms through its own OCS session. Options to evaluate:

1. Run through the existing `reconcile.command` provisioner (it already runs `occ` over SSH for the access map): list rooms from `oc_talk_rooms`/`oc_talk_attendees` (or an occ command if one exists) and run `occ talk:room:add --user <agent> <token>` for eligible rooms. Return what was joined in the reconcile JSON so the bridge logs it.
2. Alternatively, an admin-credentialed OCS call adding the agent as a participant.

Option 1 matches the current provisioner pattern (`.agents/scripts/chat-agent-nc-access.py`, which `reconcile.command` invokes) and needs no new credentials. The provisioner lists eligible rooms and adds the agent, `chat-agent-rooms.mjs` logs joined rooms from the reconcile result, and `chat-agent.md` documents `autoJoin`.

## Files Scope

- `.agents/scripts/chat-agent-nc-access.py`
- `.agents/scripts/chat-agent-rooms.mjs`
- `.agents/services/communications/chat-agent.md`

## Acceptance criteria

- With `autoJoin` unset: no behaviour change.
- With `autoJoin.groups` set: after one reconcile pass, the agent is a participant of every eligible group room and of no room with a participant outside those groups, a guest, or a federated user; excluded tokens are skipped.
- Joins are logged once (idempotent on later passes).

## Verification

Run the provisioner against a test Nextcloud (or the deployment with a dry-run flag that prints the rooms it would join), confirm the list, then run for real and check `chat-agent-helper.sh rooms <profile>` lists the new channels.

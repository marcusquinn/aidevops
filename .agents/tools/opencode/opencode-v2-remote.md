---
description: OpenCode V2 remote access — Mobile pairing and remote Desktop onboarding over mesh VPN or tunnel
mode: subagent
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# OpenCode V2 Remote Access (Mobile & Remote Desktop)

OpenCode Mobile (Android/iOS) and a remote OpenCode V2 Desktop app connect only
to the shared isolated V2 background service (`opencode2`), not the V1 managed
service (`aidevops opencode service`; see `reference/opencode-service.md`).
Complete `aidevops opencode-runtime migrate-credentials` and `migrate-history`
before binding off loopback; `opencode2 service set hostname|port|password`
stops the running service and interrupts live sessions.

## Transport options

- **Remote tunnel (`opencode2 pair --remote`)**: exposes the service to the
  internet behind an OpenTunnel HTTPS URL (prompts for confirmation; `--yes`
  for non-interactive use).
- **Private mesh (Tailscale/NetBird)**: WireGuard encrypts only mesh traffic.
  Either bind the mesh IP directly (local clients then require the mesh up; to
  run loopback-only `migrate-*` or `opencode-rune` helpers, temporarily run
  `opencode2 service unset hostname && opencode2 service start`, then restore
  the mesh hostname and run `opencode2 service start` again), or bind `0.0.0.0`
  with host firewall rules restricting the port to loopback and the mesh
  interface (without a firewall, `0.0.0.0` exposes plain HTTP + Basic auth on
  all interfaces). Use the opt-in dry-run-first helper to preview and manage
  those rules (macOS `pf` fenced anchor or Linux `nftables`/`ufw`; requires
  `sudo` to apply):

  ```bash
  aidevops opencode-runtime firewall enable --dry-run
  sudo aidevops opencode-runtime firewall enable
  aidevops opencode-runtime firewall status
  sudo aidevops opencode-runtime firewall disable
  ```

  Mesh ACLs must allow the phone or remote desktop peer/group to reach the host
  peer/group on TCP `<port>` (default `4097`; in NetBird, when the default
  All-to-All policy is disabled, add a client-group to host-group rule for
  TCP `<port>`).
- **LAN wildcard (`opencode2 service set hostname 0.0.0.0`, then `opencode2 pair`)**:
  plain HTTP with Basic auth exposed on every network interface. Local aidevops
  helpers (`migrate-*`, `opencode-rune`) rewrite `0.0.0.0`/`[::]` registrations
  to `127.0.0.1`/`[::1]` so credentials never leave loopback. Roll back anytime
  with `opencode2 service unset hostname`.

## OpenCode Mobile pairing (V2 only)

Pair over a private mesh with `opencode2 pair --url http://<mesh-ip>:<port>`.
Use the literal `<mesh-ip>` (not a mesh DNS name) when mesh DNS management is
disabled for the phone. Before scanning the QR code, open
`http://<mesh-ip>:<port>` in the phone's browser to confirm the phone can reach
the host over the mesh.

On Android with NetBird, **Private DNS provider hostname** (strict mode) can
report `"Couldn't connect"` and stall mesh DNS and traffic; set Android Private
DNS to **Automatic** (which keeps opportunistic DoT on NetBird Android 0.6.1+
via `netbirdio/android-client#266`, or **Off** on older clients / if Automatic
still fails) and reconnect the VPN before pairing.

## OpenCode Desktop on another machine (V2)

Connect an OpenCode V2 Desktop app on another machine (for example, Windows or
Linux Desktop attaching over Tailscale/NetBird to a macOS `opencode2` host):

1. **Server URL & mesh ACLs**: Add the remote server as
   `http://<mesh-ip>:<port>` (default port `4097`), using the same `0.0.0.0` +
   host firewall (or mesh-IP bind) setup described above. Ensure the remote
   desktop peer belongs to a mesh ACL group allowed to reach the host peer on
   TCP `<port>` (the same group/policy used for phones).
2. **HTTP Basic authentication**: Use username `opencode` and the service
   password stored locally on the host in
   `~/.aidevops/runtimes/opencode-v2/state/opencode/service.json` (`.password`).
   Read it directly on the host (for example,
   `jq -r '.password' ~/.aidevops/runtimes/opencode-v2/state/opencode/service.json`);
   never paste the password into chat, tickets, or logs.
3. **Client/service version skew**: OpenCode Desktop auto-updates independently
   (for example, 2.6.x), while the isolated host `opencode2` service tracks the
   pinned `testedVersion` in `.agents/configs/opencode-runtime-profiles.json`
   (for example, 2.5.x). Minor client-ahead skew often works over the V2 HTTP
   API, but if UI/API mismatches occur, compare Desktop's About version with
   `opencode2 --version` and the running `.version` in `service.json`, and
   verify `aidevops update` has converged the host runtime.
4. **Expected LAN timeouts with host firewall**: When host firewall rules drop
   TCP `<port>` on LAN interfaces and allow only loopback plus the mesh
   interface, connections to the host's LAN IP will time out by design. Always
   connect remote Desktop clients to `http://<mesh-ip>:<port>`.
5. **Troubleshooting V1/V2 CLI mix-ups and stray raw `serve` processes**:
   - On hosts where global `opencode` is V1 (such as Homebrew macOS), always
     run V2 service commands via `opencode2` (`opencode service ...` is parsed
     as a directory argument by V1).
   - Never invoke the raw runtime binary
     (`~/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin/opencode2 serve --service`)
     directly: it bypasses the `~/.local/bin/opencode2` shim's XDG isolation,
     binds `127.0.0.1:<port>` against default V1 XDG directories
     (`~/.local/state/opencode/service.json`), and makes the isolated service
     look stopped.
   - **Recovery**: Because the `~/.local/bin/opencode2` shim unconditionally
     exports isolated `XDG_*` roots, stop the stray raw process using the raw
     binary with clean XDG environment variables, confirm no stray listener
     remains, then start the isolated service via the shim:

```bash
env -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_STATE_HOME \
  ~/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin/opencode2 service stop
~/.local/bin/opencode2 service start
```

## Reboot recovery

`opencode2` starts on demand (`Service.ensure`). After a reboot, run
`opencode2 service start` locally or enable the opt-in one-shot login trigger:

```bash
aidevops opencode-runtime reboot-trigger enable --dry-run
aidevops opencode-runtime reboot-trigger enable --now
```

This installs `sh.aidevops.opencode2-boot-trigger.plist`
(`RunAtLoad: true, KeepAlive: false`) on macOS or
`aidevops-opencode2-boot-trigger.service` (`Type=oneshot, KillMode=process`) on
Linux so it never fights `Service.ensure` or `opencode2 service restart`
(`anomalyco/opencode#65544`).

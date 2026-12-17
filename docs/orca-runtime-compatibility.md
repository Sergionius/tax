# Orca Runtime compatibility

The private Orca protocol is used only by the Mac-side `OrcaRuntimeAdapter`. It is not part of the tax remote protocol and must never be implemented in the backend or iOS app.

## Pinned build

| tax probe | Orca version | Orca commit | Runtime daemon protocol | Result |
|---|---:|---|---:|---|
| Phase 0 | 1.4.188 | `2b1254d68192676e04674c2826e5f8f63992f1ad` | 36 | inventory, snapshot, and incremental stream verified |
| Update smoke | 1.4.190 | `b755629f3776150a50d9d9ecceeefae0bd51f252` | 36 | inventory, packaged adapter, snapshot, incremental output, input, and resize verified |
| Helper relocation | 1.4.249 | not recorded | not checked | local inventory and terminal snapshot verified; incremental output, input, resize, and reconnect not yet checked |

Observed runtime capabilities required by the adapter:

- `terminal.binary-stream.v1`
- `terminal.multiplex.v1`
- `runtime.status.compat.v1`

## Discovery and authentication

Orca writes `orca-runtime.json` in its user-data directory. The file identifies the runtime generation and available transports:

- authenticated newline-delimited JSON RPC on a local Unix socket;
- an E2EE WebSocket used for streaming methods.

The Unix socket authenticates with the per-runtime token in the metadata file. It supports one-shot methods such as `status.get`, `worktree.ps`, `terminal.list`, and `terminal.read`, but intentionally rejects streaming methods.

The WebSocket requires an Orca pairing offer. Its handshake uses an ephemeral Curve25519 key pair and the public key pinned in the offer. After authentication, `terminal.multiplex` carries JSON control events plus encrypted binary terminal frames. Pairing credentials are secrets: do not put them in command-line arguments, logs, fixtures, or Git. The probe accepts them only through `TAX_ORCA_PAIRING_CODE` or a mode-0600 file.

## Terminal stream

`terminal.multiplex` starts as a streaming RPC, then accepts a binary `Subscribe` frame on control stream 0. Each terminal gets a positive stream ID. Binary frames use a 16-byte little-endian header followed by a payload:

- byte 0: kind (`0x74`)
- byte 1: version (`1`)
- byte 2: opcode
- byte 3: reserved
- bytes 4–7: stream ID
- bytes 8–15: sequence number (high word, then low word)

A subscription emits `SnapshotStart`, one or more `SnapshotChunk` frames, and `SnapshotEnd` before incremental `Output`/`OutputSpan` frames. Flow-controlled output must be acknowledged. A sequence gap or reconnect requires a new snapshot; input must not be replayed automatically.

## Probe

```bash
# Credential-free inventory through local authenticated RPC
scripts/orca-runtime-probe.cjs inventory

# True snapshot + incremental stream through Orca's E2EE WebSocket
scripts/orca-runtime-probe.cjs stream \
  --terminal term_… \
  --pairing-code-file ~/.config/tax/orca-probe-pairing \
  --duration-ms 5000
```

The probe uses the same bundled standalone transport (`src/tax/resources/orca-transport.cjs`) as the working terminal bridge. Streaming requires a pairing code; without one, `inventory` still works through the local `orca` CLI and remains credential-free. Stream mode is strictly read-only: it never sends terminal input. A missing or damaged bundle is an explicit failure, never a degraded preview.

## Mac runtime adapter

`src/tax/orca_runtime.py` is the stable boundary consumed by the future remote host. It exposes tax-owned workspace, terminal, event, and diagnostic models while containing all private Orca method names and response mapping.

Control operations use authenticated local Runtime RPC. Terminal subscriptions use the packaged `orca-runtime-terminal-bridge.cjs`, which loads the bundled standalone transport next to itself, maintains Orca's E2EE WebSocket, and multiplexes snapshot, incremental output, input, resize, and resnapshot frames. The bridge is shipped inside the Python wheel; `scripts/orca-runtime-terminal-bridge.cjs` is a development wrapper. Nothing is loaded from the installed Orca app, and there is no CLI polling or text screen preview: a missing or damaged transport bundle is reported as an explicit structured error, and connection failures never spawn the `orca` CLI.

The adapter requires a dedicated Orca pairing code for streaming. Create it through Orca's pairing UI and save it in a mode-0600 file. Do not copy tokens directly from Orca's private device registry. This credential authenticates `tax remote-host` to the local Orca Runtime and is separate from the tax E2EE key introduced in Phase 2. The bridge validates the pairing code locally and pins the connection to the offer's endpoint and host public key; the device token (and paired device id when present) identifies the paired device.

Mutating one-shot RPC calls are never retried because a disconnected response has an ambiguous outcome. Read-only calls use bounded exponential backoff. Stream reconnect belongs to the remote host lifecycle: discard the old generation and request a fresh subscription/snapshot rather than replaying input.

## Quick Commands

Quick Commands are read from Orca on the Mac. TAX never creates, edits, or deletes them: the saved list in Orca is the single source of truth, and TAX keeps no local copy. The adapter fetches the list fresh through the local Runtime RPC whenever the device opens a workspace or launches a command.

Additional private one-shot methods are used by `OrcaRuntimeAdapter`:

- `settings.getTerminalQuickCommands` (read-only) returns the saved commands with `id`, `label`, and `scope` (`global`, or `repo` with `repoId`), plus either `action: "terminal-command"` with `command` and `appendEnter`, or `action: "agent-prompt"` with `agent` and `prompt`. Entries with an unknown shape or action are skipped; the command and prompt text is kept in full. A malformed response is never replaced with an empty list.
- `session.tabs.createTerminal` (mutating) creates the terminal that runs the command. An executed terminal command is sent with `startupCommandDelivery: "shell-ready"`, so Orca delivers it once the new shell is ready, and its non-empty lines are joined with `"; "` to match Orca's own merge rule. An agent prompt is sent as `agent` plus `agentPrompt`. With `appendEnter=false` the host creates an empty terminal and uses Orca's `terminal.send` with `enter: false` to insert the text without executing it. Raw PTY input must not be used here: embedded newlines could run a command.

These methods belong to Orca's private settings/session API. The pinned-build table above verifies the existing terminal protocol, not an end-to-end Quick Commands launch. An Orca release may omit or change these methods; the required-capability probe does not cover them.

Failures are explicit and never silently degraded:

- an RPC rejection (for example an unknown method on an older Orca build) raises `OrcaRuntimeError` carrying Orca's error code and surfaces on the device as a visible `protocol.error`;
- an unexpected response shape raises `OrcaRuntimeError("invalid_runtime_response", …)` — "Orca returned an unexpected Quick Commands response" or "Orca did not return the created terminal";
- the remote host resolves a launch by command ID against a freshly read list, so a stale or foreign command fails with "quick command is not available" or "quick command does not apply to this workspace"; the device sends only the ID, never command text.

## Distribution and compatibility

TAX distributes its own adapter code (`src/tax/orca_runtime.py`, the terminal bridge `src/tax/resources/orca-runtime-terminal-bridge.cjs`) plus a standalone transport bundle, `src/tax/resources/orca-transport.cjs`, compiled from the pinned Orca sources (release 1.4.310, commit `595676ff386d0cff5b47839ee01415d6c3bdf858`, checksum-verified archive; see `tools/orca-transport/README.md` and `src/tax/resources/orca-transport-manifest.json`). The bundle exposes pairing-code parsing, the streaming subscription transport, single-request clients, and the terminal stream codec with the tweetnacl/ws/zod libraries included, so it loads without installed Orca, external `node_modules`, or `NODE_PATH`. Both the terminal bridge and the probe load this bundle and use one consistent set of pairing, connection, and transport functions from the pinned Orca version; no helpers are loaded from the installed Orca build at runtime. A missing or damaged bundle produces an explicit structured error rather than a silent downgrade.

The adapter depends on a compatible installed Orca version. The pinned-build table above records the only version combinations that have actually been verified; nothing else is guaranteed to work. The private Orca protocol is not a stable interface: any Orca release may rename methods, change framing, or move helpers, and TAX makes no promise of stability for it. Other incompatible wire contracts must fail explicitly. After every Orca update the smoke test below must be re-run.

## Update smoke test

After every Orca update:

1. run inventory and confirm open workspaces/terminals match `orca worktree ps` and `orca terminal list`;
2. run `tax remote-smoke`; it creates and closes its own temporary terminal, subscribes with a 40×20 viewport, waits for the registered initial snapshot, sends binary input, and checks a unique incremental marker with ANSI/UTF-8 intact;
3. confirm the binary resize event and `stty size` both report the requested PTY dimensions, then confirm a second subscription to that terminal receives a fresh generation and snapshot;
4. separately interrupt the relay connection and confirm the host lifecycle resubscribes from a new snapshot—`remote-smoke`'s same-session resubscribe does not simulate a transport interruption;
5. launch one saved Quick Command of each type and confirm the terminal command runs in the new terminal and the agent prompt opens;
6. only after running the checks against a real Orca release, add or update its row in the pinned-build table; a passing unit test or package smoke is not evidence of private-runtime compatibility;
7. regenerate only sanitized fixtures.

Never commit runtime metadata, device tokens, pairing URLs, public/private key material, absolute user paths, terminal output, or command contents.

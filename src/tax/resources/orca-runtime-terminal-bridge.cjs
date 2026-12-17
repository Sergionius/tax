#!/usr/bin/env node
'use strict';

// Private Orca terminal protocol bridge. Its stdout is NDJSON consumed only by
// tax-agent; terminal bytes are base64 and are never written to diagnostics.
//
// Pairing, transport, and terminal stream helpers all come from the standalone
// bundle shipped next to this bridge (orca-transport.cjs). Nothing is loaded
// from the installed Orca app, and there is deliberately no text or CLI
// fallback when the bundle is missing or damaged.
//
// Stream contract (verified against Orca 1.4.310, commit
// 595676ff386d0cff5b47839ee01415d6c3bdf858): the RPC channel delivers
// {type: 'ready'} then, after
// the Subscribe control frame, {type: 'subscribed'} with the applied geometry;
// binary frames then flow on the subscribed slot stream. Snapshots arrive as
// SnapshotStart (JSON meta, no inline data) + SnapshotChunk* + SnapshotEnd and
// are forwarded byte-for-byte. Incremental output arrives as Output (raw UTF-8
// bytes) or OutputSpan ({data, rawLength, transformed} JSON) and is acked with
// {bytes: payload.byteLength} while the ackOutput capability is declared.
// Input travels as binary Input frames (UTF-8), never as CLI arguments; write
// refusals arrive as WriteUnavailable frames and are reported without ending
// the stream. The host confirms real PTY resizes with Resized frames (or a
// full snapshot restream when the width changes); ClaimViewport is a
// desktop-only mechanism that mobile subscribers do not send.

const fs = require('node:fs');
const path = require('node:path');
const readline = require('node:readline');

const CONTROL_STREAM_ID = 0;
const TERMINAL_STREAM_ID = 1;
const CONNECT_TIMEOUT_MS = 15_000;
const SUBSCRIBE_CONFIRM_TIMEOUT_MS = 15_000;
const INITIAL_SNAPSHOT_TIMEOUT_MS = 20_000;
const MAX_COLUMNS = 1000;
const MAX_ROWS = 1000;

function fatal(message) {
  process.stdout.write(`${JSON.stringify({ type: 'error', message })}\n`);
  process.exit(1);
}

function parseArgs(argv) {
  const result = {};
  for (let index = 0; index < argv.length; index += 1) {
    const flag = argv[index];
    const value = argv[index + 1];
    if (flag === '--terminal' && value) result.terminal = value;
    else if (flag === '--pairing-code-file' && value) result.pairingCodeFile = value;
    else if (flag === '--columns' && value) result.columns = Number(value);
    else if (flag === '--rows' && value) result.rows = Number(value);
    else fatal(`unknown or incomplete argument: ${flag}`);
    index += 1;
  }
  if (!result.terminal || !result.pairingCodeFile || !Number.isInteger(result.columns) || !Number.isInteger(result.rows) || result.columns < 1 || result.rows < 1 || result.columns > MAX_COLUMNS || result.rows > MAX_ROWS) {
    fatal('terminal, pairing code file, and valid dimensions are required');
  }
  return result;
}

function loadTransport() {
  // Resolved relative to this bridge, so it works from the repository, the
  // development wrapper, and the installed wheel alike; no NODE_PATH, external
  // node_modules, or installed Orca is involved.
  const transportPath = path.join(__dirname, 'orca-transport.cjs');
  try {
    return { transport: require(transportPath) };
  } catch (error) {
    return { transportPath, error };
  }
}

function readPairing(file) {
  const stat = fs.statSync(file);
  if ((stat.mode & 0o077) !== 0) fatal('pairing code file must have mode 0600');
  return fs.readFileSync(file, 'utf8').trim();
}

// Strict UTF-8: the runtime replaces invalid sequences, so refusing them here
// keeps ambiguous bytes off the wire instead of silently corrupting input.
const strictTextDecoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const loaded = loadTransport();
  if (!loaded.transport) {
    fatal(`bundled Orca transport is unavailable at ${loaded.transportPath}: ${loaded.error.message}`);
  }
  const code = readPairing(args.pairingCodeFile);
  const pairing = loaded.transport.parsePairingCode(code);
  if (!pairing) fatal('invalid Orca pairing code');
  // The connection pins the endpoint and host public key of the verified
  // pairing offer; the device token (and paired device id when present)
  // identifies this paired device to the runtime.
  const connection = {
    endpoint: pairing.endpoint,
    hostPublicKeyB64: pairing.publicKeyB64,
    credential: { kind: 'token', deviceToken: pairing.deviceToken },
    ...(pairing.pairedDeviceId ? { pairedDeviceId: pairing.pairedDeviceId } : {}),
  };

  const protocol = loaded.transport;
  const opcodes = protocol.TerminalStreamOpcode;
  let subscription = null;
  let closed = false;
  let subscribed = false;
  let terminalStreamId = TERMINAL_STREAM_ID;
  let snapshotInfo = null;
  let snapshotChunks = [];
  let watchdog = null;
  // Frames built before the dial promise resolves are queued here: callbacks
  // (including `ready`) are delivered by socket events, so a Subscribe built
  // before the subscription object is saved must not be dropped.
  let queuedFrames = [];

  const emit = (event) => {
    if (closed && event.type !== 'closed') return;
    process.stdout.write(`${JSON.stringify(event)}\n`);
  };
  const send = (streamId, opcode, payload = new Uint8Array()) => {
    if (closed) return false;
    const bytes = protocol.encodeTerminalStreamFrame({ opcode, streamId, seq: 0, payload });
    if (!subscription) {
      queuedFrames.push(bytes);
      return true;
    }
    return subscription.sendBinary(bytes);
  };
  const stopWatchdog = () => {
    if (watchdog) {
      clearTimeout(watchdog);
      watchdog = null;
    }
  };
  const armWatchdog = (message, timeoutMs) => {
    stopWatchdog();
    watchdog = setTimeout(() => {
      watchdog = null;
      emit({ type: 'error', message });
      finish();
    }, timeoutMs);
    watchdog.unref?.();
  };
  const finish = () => {
    if (closed) return;
    const wasSubscribed = subscribed;
    subscribed = false;
    closed = true;
    stopWatchdog();
    queuedFrames = [];
    // Unsubscribe releases the host slot; the socket close below releases the
    // connection itself. Exactly one `closed` event is ever emitted.
    if (wasSubscribed && subscription) {
      subscription.sendBinary(
        protocol.encodeTerminalStreamFrame({ opcode: opcodes.Unsubscribe, streamId: terminalStreamId, seq: 0, payload: new Uint8Array() }),
      );
    }
    subscription?.close();
    emit({ type: 'closed' });
    setImmediate(() => process.exit(0));
  };

  subscription = await protocol.subscribeRemoteRuntimeTransport(
    connection,
    'terminal.multiplex',
    {},
    CONNECT_TIMEOUT_MS,
    {
      onResponse(response) {
        if (response?.ok !== true) {
          emit({ type: 'error', message: response?.error?.message || 'terminal stream failed' });
          finish();
          return;
        }
        const event = response.result;
        if (event?.type === 'ready') {
          send(
            CONTROL_STREAM_ID,
            opcodes.Subscribe,
            protocol.encodeTerminalStreamJson({
              streamId: TERMINAL_STREAM_ID,
              terminal: args.terminal,
              // Mobile subscriber: Orca fits the PTY to this viewport at
              // subscribe time and applies later Resize frames to it;
              // ClaimViewport is a desktop-only mechanism never sent here.
              client: { id: 'tax-agent', type: 'mobile' },
              viewport: { cols: args.columns, rows: args.rows },
              capabilities: { ackOutput: 1, writeUnavailable: 1 },
            }),
          );
          armWatchdog('terminal subscription was not confirmed in time', SUBSCRIBE_CONFIRM_TIMEOUT_MS);
        } else if (event?.type === 'subscribed') {
          if (!Number.isInteger(event.streamId) || event.streamId < 1) {
            emit({ type: 'error', message: 'Orca returned an invalid terminal stream id' });
            finish();
            return;
          }
          terminalStreamId = event.streamId;
          subscribed = true;
          armWatchdog('initial terminal snapshot was not delivered in time', INITIAL_SNAPSHOT_TIMEOUT_MS);
        } else if (event?.type === 'error') {
          emit({ type: 'error', message: event.message || 'terminal stream failed' });
        } else if (event?.type === 'end') {
          finish();
        }
      },
      onBinary(bytes) {
        const frame = protocol.decodeTerminalStreamFrame(bytes);
        if (!frame || frame.streamId !== terminalStreamId) return;
        if (frame.opcode === opcodes.SnapshotStart) {
          // Snapshots are assembled from raw chunk bytes only; ANSI sequences
          // and control characters are never decoded, stripped, or rebuilt.
          snapshotInfo = protocol.decodeTerminalStreamJson(frame.payload);
          snapshotChunks = [];
        } else if (frame.opcode === opcodes.SnapshotChunk) {
          snapshotChunks.push(Buffer.from(frame.payload));
        } else if (frame.opcode === opcodes.SnapshotEnd) {
          const info = snapshotInfo;
          const data = Buffer.concat(snapshotChunks);
          snapshotInfo = null;
          snapshotChunks = [];
          stopWatchdog();
          emit({
            type: 'snapshot',
            data_b64: data.toString('base64'),
            sequence: info?.seq,
            columns: info?.cols,
            rows: info?.rows,
          });
        } else if (frame.opcode === opcodes.Output || frame.opcode === opcodes.OutputSpan) {
          let data = null;
          if (frame.opcode === opcodes.Output) {
            // Forward the payload bytes exactly as received: snapshots of the
            // wire already contain whole code points, and raw forwarding keeps
            // ANSI escapes, control characters, and non-UTF-8 bytes intact.
            data = Buffer.from(frame.payload);
          } else {
            // OutputSpan carries {data, rawLength, transformed}; a malformed
            // span is a framing fault, so request a resync snapshot instead of
            // rendering garbage, and keep the flow-control credit balanced.
            const span = protocol.decodeTerminalStreamJson(frame.payload);
            if (span && typeof span.data === 'string' && typeof span.rawLength === 'number' && Number.isSafeInteger(span.rawLength) && span.rawLength >= 0 && span.transformed === true) {
              data = Buffer.from(span.data, 'utf8');
            } else {
              send(terminalStreamId, opcodes.SnapshotRequest, protocol.encodeTerminalStreamJson({}));
            }
          }
          if (data && data.length > 0) {
            emit({
              type: 'output',
              data_b64: data.toString('base64'),
              sequence: frame.seq || undefined,
            });
          }
          // Acknowledge with the unit the runtime credits (payload bytes) and
          // only because this subscriber declared ackOutput.
          send(terminalStreamId, opcodes.Ack, protocol.encodeTerminalStreamJson({ bytes: frame.payload.byteLength }));
        } else if (frame.opcode === opcodes.Resized) {
          // Only the runtime emits Resized, and only after the PTY actually
          // changed size (or re-streamed a snapshot at a new width), so this
          // event is a confirmed geometry change, never an echo of a request.
          const size = protocol.decodeTerminalStreamJson(frame.payload) || {};
          emit({ type: 'resized', columns: size.cols, rows: size.rows });
        } else if (frame.opcode === opcodes.WriteUnavailable) {
          // A refused write is not a transport failure: report it once and
          // keep the stream open; ambiguously delivered input is never resent.
          emit({ type: 'write_unavailable', message: 'Orca rejected terminal input' });
        } else if (frame.opcode === opcodes.Error) {
          emit({ type: 'error', message: protocol.decodeTerminalStreamText(frame.payload) });
        }
      },
      onError(error) {
        emit({ type: 'error', message: error.message || 'terminal stream failed' });
        finish();
      },
      onClose: finish,
    },
  );
  if (closed) {
    // finish() ran while the dial was still in flight.
    subscription.close();
    return;
  }
  const pending = queuedFrames;
  queuedFrames = [];
  for (const bytes of pending) {
    if (!subscription.sendBinary(bytes)) {
      emit({ type: 'error', message: 'terminal stream rejected a pending control frame' });
      finish();
      return;
    }
  }

  const input = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  input.on('line', (line) => {
    let command;
    try { command = JSON.parse(line); } catch { emit({ type: 'error', message: 'invalid bridge command' }); return; }
    if (command.type === 'close') finish();
    else if (command.type === 'snapshot') {
      // Untagged request: the runtime suppresses output already covered by the
      // snapshot sequence, so the fresh image never doubles applied bytes.
      send(terminalStreamId, opcodes.SnapshotRequest, protocol.encodeTerminalStreamJson({}));
    } else if (command.type === 'resize') {
      const columns = Number(command.columns);
      const rows = Number(command.rows);
      if (!Number.isInteger(columns) || !Number.isInteger(rows) || columns < 1 || rows < 1 || columns > MAX_COLUMNS || rows > MAX_ROWS) {
        emit({ type: 'error', message: 'invalid terminal dimensions' });
        return;
      }
      send(terminalStreamId, opcodes.Resize, protocol.encodeTerminalStreamJson({ cols: columns, rows }));
    } else if (command.type === 'input') {
      let data;
      try { data = Buffer.from(String(command.data_b64 || ''), 'base64'); } catch { return; }
      let text;
      try {
        text = strictTextDecoder.decode(data);
      } catch {
        emit({ type: 'error', message: 'terminal input must be valid UTF-8' });
        return;
      }
      if (text) send(terminalStreamId, opcodes.Input, protocol.encodeTerminalStreamText(text));
    } else emit({ type: 'error', message: 'unknown bridge command' });
  });
  input.on('close', finish);
}

main().catch((error) => fatal(error instanceof Error ? error.message : String(error)));

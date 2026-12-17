#!/usr/bin/env node
'use strict';

// Test-only stand-in for orca-transport.cjs used by pytest to exercise the
// terminal bridge end to end without a live Orca runtime.
//
// The bridge resolves its transport module relative to its own location, so a
// test copies the bridge into an isolated directory together with this file
// named orca-transport.cjs. No production switch or user-facing override is
// involved: production always loads the real bundle.
//
// All codec functions are re-exported from the REAL bundled artifact (path in
// TAX_ORCA_STUB_REAL_TRANSPORT), so every frame the bridge sends or receives
// is built and parsed by genuine Orca 1.4.310 protocol code. Only
// subscribeRemoteRuntimeTransport is replaced: it plays a scripted host from
// the scenario JSON (TAX_ORCA_STUB_SCENARIO) and records every received frame
// as JSONL in TAX_ORCA_STUB_LOG for assertions.
//
// Scenario schema (all fields optional, delays in milliseconds):
//   readyAfterMs        delay of the {type: 'ready'} RPC event after dial start
//   dialResolveAfterMs  delay before the subscription object resolves (default
//                       20ms, after `ready`, so the bridge must queue frames)
//   subscribedAfterMs   delay of the {type: 'subscribed'} event after Subscribe
//   subscribed          object spread into the subscribed event
//   failSubscribe       {afterMs, message} -> transport error instead of ready
//   binary              [{afterMs, opcode, json|text|bytesB64, streamId}]
//   snapshot            {afterMs, header, chunksB64} -> replayable snapshot
//   echoInput           echo every Input frame back as an Output frame
//   refuseInput         answer every Input frame with WriteUnavailable
//   confirmResize       answer every Resize frame with a Resized event
//   resnapshotOnRequest replay `snapshot` on SnapshotRequest frames
//   endAfterMs          delay of the {type: 'end'} event after dial start

const fs = require('node:fs');
const real = require(process.env.TAX_ORCA_STUB_REAL_TRANSPORT);

module.exports = { ...real };

const streamIdOf = (name) => real.TerminalStreamOpcode[name];

function loadScenario() {
  const path = process.env.TAX_ORCA_STUB_SCENARIO;
  if (!path) throw new Error('TAX_ORCA_STUB_SCENARIO is not set');
  return JSON.parse(fs.readFileSync(path, 'utf8'));
}

function appendLog(entry) {
  const path = process.env.TAX_ORCA_STUB_LOG;
  if (!path) return;
  fs.appendFileSync(path, `${JSON.stringify(entry)}\n`);
}

function payloadOf(step) {
  if (step.json !== undefined) return real.encodeTerminalStreamJson(step.json);
  if (step.text !== undefined) return real.encodeTerminalStreamText(step.text);
  if (step.bytesB64 !== undefined) return new Uint8Array(Buffer.from(step.bytesB64, 'base64'));
  return new Uint8Array();
}

function sendFrame(callbacks, streamId, opcodeName, step, delayMs) {
  setTimeout(() => {
    try {
      callbacks.onBinary(
        real.encodeTerminalStreamFrame({
          opcode: streamIdOf(opcodeName),
          streamId,
          seq: step?.seq ?? 0,
          payload: payloadOf(step || {}),
        }),
      );
    } catch (error) {
      callbacks.onError(error);
    }
  }, delayMs);
}

function sendEvent(callbacks, result, delayMs) {
  setTimeout(() => {
    callbacks.onResponse({ id: 'stub', ok: true, result });
  }, delayMs);
}

function sendSnapshot(callbacks, streamId, snapshot, baseDelayMs) {
  const header = { ...(snapshot.header || {}) };
  sendFrame(callbacks, streamId, 'SnapshotStart', { json: header }, baseDelayMs);
  (snapshot.chunksB64 || []).forEach((chunk, index) => {
    sendFrame(callbacks, streamId, 'SnapshotChunk', { bytesB64: chunk }, baseDelayMs + (index + 1));
  });
  sendFrame(callbacks, streamId, 'SnapshotEnd', {}, baseDelayMs + 1 + (snapshot.chunksB64 || []).length);
}

module.exports.subscribeRemoteRuntimeTransport = function subscribe(
  connection,
  method,
  params,
  timeoutMs,
  callbacks,
  options,
) {
  if (method !== 'terminal.multiplex') {
    throw new Error(`stub transport only implements terminal.multiplex, got ${method}`);
  }
  appendLog({ type: 'dial', endpoint: connection.endpoint, method, timeoutMs });
  const scenario = loadScenario();
  let slotStreamId = null;
  let snapshotStep = null;
  let closed = false;

  const finish = () => {
    if (closed) return;
    closed = true;
    appendLog({ type: 'close' });
    callbacks.onClose?.();
  };

  const deliver = (step) => {
    const streamId = step.streamId ?? slotStreamId ?? 1;
    sendFrame(callbacks, streamId, step.opcode, step, step.afterMs ?? 0);
  };

  const replaySnapshot = () => {
    if (!snapshotStep) return;
    sendSnapshot(callbacks, slotStreamId ?? 1, snapshotStep.snapshot, snapshotStep.afterMs ?? 0);
  };

  if (scenario.failSubscribe) {
    const failure = scenario.failSubscribe;
    setTimeout(() => {
      callbacks.onError(new Error(failure.message || 'runtime_timeout'));
      finish();
    }, failure.afterMs ?? 5);
    return new Promise(() => {});
  }

  sendEvent(callbacks, { type: 'ready' }, scenario.readyAfterMs ?? 5);
  if (scenario.endAfterMs !== undefined && scenario.endAfterMs !== null) {
    setTimeout(() => {
      sendEvent(callbacks, { type: 'end', ...(scenario.end || {}) }, 0);
    }, scenario.endAfterMs);
  }

  const subscription = {
    requestId: 'stub',
    close: finish,
    sendBinary(bytes) {
      if (closed) return false;
      const frame = real.decodeTerminalStreamFrame(Buffer.from(bytes));
      if (!frame) {
        appendLog({ type: 'undecodable', bytesB64: Buffer.from(bytes).toString('base64') });
        return true;
      }
      const opcodeName = Object.entries(real.TerminalStreamOpcode).find(
        ([, value]) => value === frame.opcode,
      )?.[0];
      const entry = {
        type: 'frame',
        opcode: opcodeName,
        streamId: frame.streamId,
        seq: frame.seq,
        payloadBytes: frame.payload.byteLength,
      };
      if (opcodeName === 'Subscribe' || opcodeName === 'Resize' || opcodeName === 'SnapshotRequest') {
        entry.json = JSON.parse(real.decodeTerminalStreamText(frame.payload));
      } else if (opcodeName === 'Input' || opcodeName === 'Output' || opcodeName === 'SnapshotChunk') {
        entry.bytesB64 = Buffer.from(frame.payload).toString('base64');
      } else if (opcodeName === 'Ack') {
        entry.json = JSON.parse(real.decodeTerminalStreamText(frame.payload));
      }
      appendLog(entry);

      if (opcodeName === 'Subscribe') {
        // The slot stream id lives in the Subscribe payload; the frame header
        // stream id is the control stream (0) the request rode in on.
        const slotId = entry.json?.streamId ?? 1;
        slotStreamId = slotId;
        const subscribed = { type: 'subscribed', streamId: slotId, ...(scenario.subscribed || {}) };
        sendEvent(callbacks, subscribed, scenario.subscribedAfterMs ?? 5);
        if (scenario.snapshot) {
          snapshotStep = { snapshot: scenario.snapshot, afterMs: scenario.snapshot.afterMs ?? 0 };
          sendSnapshot(callbacks, slotId, scenario.snapshot, scenario.snapshot.afterMs ?? 0);
        }
        (scenario.binary || []).forEach(deliver);
      } else if (opcodeName === 'Input' && scenario.echoInput) {
        sendFrame(callbacks, frame.streamId, 'Output', { bytesB64: entry.bytesB64 }, 5);
      } else if (opcodeName === 'Input' && scenario.refuseInput) {
        sendFrame(callbacks, frame.streamId, 'WriteUnavailable', {}, 5);
      } else if (opcodeName === 'Resize' && scenario.confirmResize) {
        sendFrame(
          callbacks,
          frame.streamId,
          'Resized',
          { json: { cols: entry.json.cols, rows: entry.json.rows, reason: 'stub' } },
          5,
        );
      } else if (opcodeName === 'SnapshotRequest' && scenario.resnapshotOnRequest) {
        replaySnapshot();
      }
      return true;
    },
  };
  // Resolve only after a delay so `ready` (and any scripted events) is
  // delivered through socket-style callbacks before the caller can save the
  // subscription object; a correct caller queues its frames until then.
  return new Promise((resolve) => {
    setTimeout(() => resolve(subscription), scenario.dialResolveAfterMs ?? 20);
  });
};

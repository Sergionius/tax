// Minimal public surface of the standalone Orca transport bundled with TAX.
//
// Everything is imported from the pinned Orca source snapshot extracted under
// .source/ by build.mjs (see package.json, build.mjs, and README.md). Only the
// functions consumed by the terminal bridge and the diagnostic probe are
// exported; nothing else from the Orca tree is reachable.

export {
  decodePairingOffer,
  encodePairingOffer,
  parsePairingCode,
  parsePairingCodeDetailed
} from './.source/orca-595676ff386d0cff5b47839ee01415d6c3bdf858/src/shared/remote-runtime/pairing/pairing';

export {
  subscribeRemoteRuntimeTransport
} from './.source/orca-595676ff386d0cff5b47839ee01415d6c3bdf858/src/shared/remote-runtime/requests/remote-runtime-subscription-transport';

export {
  sendRemoteRuntimeRequestOnSocket
} from './.source/orca-595676ff386d0cff5b47839ee01415d6c3bdf858/src/shared/remote-runtime/requests/remote-runtime-request-socket';

export {
  TERMINAL_STREAM_JSON_MAX_BYTES,
  TERMINAL_STREAM_JSON_STRUCTURE_LIMITS,
  TerminalStreamOpcode,
  decodeTerminalInputAck,
  decodeTerminalStreamFrame,
  decodeTerminalStreamJson,
  decodeTerminalStreamText,
  encodeTerminalInputAck,
  encodeTerminalStreamFrame,
  encodeTerminalStreamJson,
  encodeTerminalStreamText,
  readTerminalStreamFrameId,
  writeTerminalStreamFrameId
} from './.source/orca-595676ff386d0cff5b47839ee01415d6c3bdf858/src/shared/terminal/stream/terminal-stream-protocol';

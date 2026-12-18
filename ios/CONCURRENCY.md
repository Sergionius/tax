# iOS concurrency rules

## Isolation and state ownership

- SwiftUI views, observable feature models, navigation, terminal rendering pipeline, and SwiftTerm coordinator are MainActor-isolated.
- `RemoteSession` and `RemoteClient` are actors. `RemoteSession` alone owns the active connection/configuration, generation, reader, request matching, reconnect, and active terminal subscription. Crypto state is confined to its client owner.
- Device registration is actor-isolated. Domain values, DTOs crossing concurrency boundaries, and repository contracts use `Sendable` as appropriate.
- Every mutable state has one owner. UI models adapt domain results; they do not become a second source of transport/session truth.

## Tasks, cancellation, and actor reentrancy

Long-lived work must have an explicit owner, start/stop lifecycle, and cancellation path. Prefer structured concurrency and view `.task`/`.task(id:)` for screen-lifetime work. For unavoidable unstructured tasks launched from callbacks, retain/cancel them or document why they are bounded and safe. Never use `Task.detached` or weaken strict checking as a shortcut.

Treat every `await` in an actor as a reentrancy point. Before writing a result or handling an error after suspension, verify the configuration/generation/request/screen identity still matches. Cancellation alone is insufficient: dependencies may return after cancellation, so stale results must also be rejected. Do not retry non-idempotent commands, terminal input, Quick Commands, or file mutations after ambiguous outcomes.

## Streams, timeouts, and reconnect

There is one WebSocket reader. Request waiters are installed before sending and are completed exactly once on response, server error, send failure, cancellation, timeout, or disconnect. Use managed/injectable time for reconnect and timeout behavior in tests, not wall-clock sleeps.

Terminal delivery is memory-bounded and ordered: snapshot precedes output, and stream ID, generation, and sequence are checked. Do not silently drop bytes or mix generations. On overflow/gap, terminate with a controlled resubscription/resynchronization error. Coalesce only adjacent output within one stream; never merge a snapshot boundary. Session/phase observation is also bounded and immediately yields current state.

Background, disconnect, configuration replacement, incompatibility, and owner teardown cancel reconnect/read/subscription work as appropriate. Reconnect establishes a fresh encrypted connection. Each online epoch restarts the visible screen's subscription using the current measured viewport. The WebSocket reader must never await a request whose reply it must itself dispatch. Retry replaces the same screen-owned task; neither path replays input. Only successfully loaded or saved settings drive the session; draft edits are not credentials. Revalidate generation after each suspension so late events from old connections cannot affect current state.

## Tests and diagnostics

Use deterministic fakes and controlled clocks to test cancellation races, timeout/response races, stale generations, replacement, ordering, and buffer bounds. Compilation and strict concurrency checks do not prove race freedom or task cleanup. Never log credentials, keys, server URLs, workspace paths, terminal contents, or file contents. When simulator/device, relay credentials, Thread Sanitizer, or Instruments are unavailable, record that limitation rather than claiming verification.

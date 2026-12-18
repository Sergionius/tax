# iOS architecture instructions

Before changing iOS code, read `ARCHITECTURE.md` and `CONCURRENCY.md`, then inspect the real call path, protocol contract, and relevant tests. Keep work within the requested task and preserve existing uncommitted changes. Do not infer APIs from names or duplicate an existing owner.

- Preserve the TaxDomain → TaxInfrastructure/TaxTerminal → TaxPresentation dependency direction. Only TaxTerminal may import SwiftTerm; Presentation must not import Infrastructure; Domain must remain free of UI and infrastructure imports. Run `python3 scripts/check-ios-architecture.py` after boundary changes.
- Build production dependencies in the app composition root (`AppContainer`) and pass typed dependencies/factories. Never add a global mutable singleton/service locator or a test/screenshot-mode branch in production feature logic.
- Keep state single-owned and feature models scoped to their screen/lifecycle. Avoid pass-through abstractions and broad public APIs; use private/internal/package visibility unless cross-module consumption requires public API.
- Preserve Swift 6 strict concurrency and warnings-as-errors. Do not add unjustified `@unchecked Sendable`, `nonisolated(unsafe)`, detached tasks, or compiler-warning suppressions.
- Every asynchronous task needs a clear owner and cancellation/teardown story. Recheck identity after `await`; actor isolation does not prevent stale results across reentrancy. Bound streams/buffers and never silently lose terminal bytes or replay ambiguous mutations/input.
- Keep server wire DTOs and protocol knowledge in Infrastructure. For a new operation, follow the DTO → repository → domain contract → feature model/UI flow and compatibility/test steps in `ARCHITECTURE.md`; preserve the documented server contract.
- Add/update deterministic tests with fakes for relevant behavior. Run the package suite, app tests, UI tests when applicable, and architecture/preflight checks as specified by the task. Record unavailable simulator, credentials, device, or manual checks as limitations.
- Do not print, commit, or log secrets, API/E2EE keys, private configuration, server URLs, or user/workspace/terminal/file contents. Keep local secrets out of Git and do not weaken privacy rules for diagnostics.

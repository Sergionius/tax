# iOS architecture

## Modules and dependency rule

`ios/TaxKit` is the single local Swift package. Its production targets are:

- **TaxDomain** — sendable entities, repository/storage/session contracts, and domain errors. Foundation-only; it knows no UI, transport, or concrete persistence.
- **TaxInfrastructure** — protocol DTOs, networking, crypto, repositories, Keychain and preferences. Depends on TaxDomain.
- **TaxTerminal** — renderer contract, pipeline, and SwiftTerm adapter. Depends on TaxDomain and SwiftTerm; owns all direct SwiftTerm usage.
- **TaxPresentation** — feature models/views, navigation, and design system. Depends on TaxDomain and TaxTerminal, never Infrastructure.

The app target is the composition root and depends on TaxDomain, TaxInfrastructure, and TaxPresentation. Infrastructure and Terminal are not imported from Presentation. Keep this directed graph acyclic; run `python3 scripts/check-ios-architecture.py` after changing `Package.swift` or module imports. The checker reads the resolved target dependencies with `swift package dump-package`, verifies the allowed graph and all four test targets, and scans production imports. Swift package targets cannot depend on the Xcode app target; do not introduce app-source references into the package.

## API visibility

Prefer `private` for implementation details, `internal` for same-module collaboration, and `package` only for collaboration among TaxKit targets. Use `public` only for contracts, domain values, and construction/rendering entry points consumed by the app or a different package. Do not expose wire DTOs or implementation conveniences just to make tests easier; use `@testable import` in the relevant package test target.

## Features and state ownership

Add a feature under `Sources/TaxPresentation/Features/<Feature>/` only when it has a concrete user-facing responsibility. Keep each observable model small and screen/lifecycle scoped; make mutable state `private(set)` where possible and put actions on its owner. Do not duplicate shared connection or settings state. Inject domain contracts and construct dependencies in `ios/tax/tax/App/AppContainer.swift`; expose typed model factories through `FeatureFactory`, not the container or a service locator. Do not add a generic base model, pass-through use case, or global mutable singleton.

## Adding a server operation

1. Confirm the request, response, error, idempotency, and lifecycle semantics in `docs/remote-protocol-v1.md` and the backend protocol/host implementation. Do not change server contracts as an iOS-only convenience.
2. Add or update a private Infrastructure DTO with explicit wire `CodingKeys`, plus a conversion to/from the existing domain values. Keep `JSONValue`, envelopes, and wire details out of Domain and Presentation.
3. Implement the operation in the narrow Infrastructure repository sharing the existing `RemoteSession`; register request correlation before send, validate the response and identifiers, and preserve operation IDs where the protocol requires them.
4. Extend the corresponding Domain repository contract only for a meaningful capability. Return domain values and typed errors, not DTOs or JSON.
5. Add deterministic Infrastructure tests for encoded command/payload, decoding, malformed/negative responses, identifier matching, cancellation and ambiguous failure as applicable. Add Domain tests only for domain behavior.
6. Add Presentation model/UI behavior through injected contracts, with stale-result and cancellation tests where relevant. Wire construction in AppContainer; never create a second session.
7. Run the package suite, app tests, UI tests when behavior affects the UI, the architecture check, and the relevant protocol compatibility checks. Keep persisted fields, existing keys, server order, and legacy behavior covered.

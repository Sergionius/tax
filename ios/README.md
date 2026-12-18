# tax iOS

SwiftUI client for remote Orca workspaces: terminals, files, settings, and navigation from agent push notifications (Pi, Oh My Pi, Claude Code, Codex).

- iOS 17+
- Swift 6, strict concurrency
- SwiftUI Observation (`@Observable`)
- API key in Keychain; URL and push preferences in UserDefaults
- Bundle identifiers come from `ios/Config/Public.xcconfig` (`com.example.tax` by default) and can be overridden privately via `ios/Config/Local.xcconfig`; see [`docs/LOCAL_CONFIGURATION.md`](../docs/LOCAL_CONFIGURATION.md)

## Getting started

1. Open `tax/tax.xcodeproj`.
2. Select your signing team and a physical iPhone for real APNs testing.
3. Make sure the **Push Notifications** capability is enabled.
4. In the app, open Settings and enter your server URL and API key.
5. Tap **Save Settings**, then **Request Push Registration**.

The simulator works for builds and unit/mock UI tests, but not for real APNs.

## Automated checks

From the repository root, run:

```bash
python3 scripts/check-ios-architecture.py
./scripts/preflight.sh                 # build + app unit + all four TaxKit package test targets
IOS_UI_TESTS=1 ./scripts/preflight.sh  # also UI smoke tests
```

Preflight uses `IOS_DESTINATION` when set; otherwise it selects the existing default iPhone 17 simulator destination. Set it to an available simulator if needed, for example `IOS_DESTINATION='platform=iOS Simulator,name=iPhone 18 Pro'`. The package suite uses Xcode's `TaxKit-Package` scheme from `ios/TaxKit`, separate from `taxTests` and `taxUITests` (those app-target filters do not include package tests).

For direct execution:

```bash
xcodebuild build -project ios/tax/tax.xcodeproj -scheme tax \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
xcodebuild test -project ios/tax/tax.xcodeproj -scheme tax \
  -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:taxTests
xcodebuild test -project ios/tax/tax.xcodeproj -scheme tax \
  -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:taxUITests
(cd ios/TaxKit && xcodebuild test -scheme TaxKit-Package \
  -destination 'platform=iOS Simulator,name=iPhone 17')
```

UI tests use mock app configuration by default. Only the explicit Debug live-relay test uses the real WebSocket transport, with in-memory settings and APNs disabled. It skips unless `TAX_UI_SERVER`, `TAX_UI_API_KEY` and `TAX_UI_E2EE_KEY` are provided through the test environment. Use a dedicated test host. Never put API/E2EE keys or private xcconfig values in commands, logs, or source control. Preflight and CI perform checks only; they never upload to TestFlight/App Store.

## Versions and builds

- `MARKETING_VERSION` (`CFBundleShortVersionString`) changes for a user-facing release: `major.minor.patch`.
- `CURRENT_PROJECT_VERSION` (`CFBundleVersion`) increments for every uploaded build and is never reused.
- Change both for Debug and Release configurations at the same time.
- Uploading is a separate explicit command requiring confirmation; signing credentials and the APNs `.p8` are never stored in Git.
- Release notes draft: `./scripts/release-notes.sh [previous-tag]`.

## APNs verification

Follow [`APNS_SMOKE_CHECKLIST.md`](APNS_SMOKE_CHECKLIST.md). Debug builds use the APNs sandbox; TestFlight/App Store use production.

## Structure

- `tax/tax/` — app entry, composition root, resources, and platform integration.
- `TaxKit/Sources/` — TaxDomain, TaxInfrastructure, TaxTerminal, and TaxPresentation.
- `TaxKit/Tests/` — independent tests for each package module.
- `tax/taxTests/` and `tax/taxUITests/` — app unit and mock UI tests.
- [`ARCHITECTURE.md`](ARCHITECTURE.md), [`CONCURRENCY.md`](CONCURRENCY.md), and [`AGENTS.md`](AGENTS.md) — module and concurrency rules.
- `.github/workflows/ios.yml` — simulator build, app/package unit, UI, and architecture checks.

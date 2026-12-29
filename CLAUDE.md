# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

ActionBar is a macOS menu bar app (SwiftUI) that monitors GitHub Actions workflow runs. It polls the GitHub REST API, displays run statuses in a MenuBarExtra popup, and sends native macOS notifications when runs complete. Personal build, no App Store distribution.

## Build & Run

```bash
xcodegen generate
xcodebuild -project ActionBar.xcodeproj -scheme ActionBar -configuration Release -derivedDataPath build -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
cp -R build/Build/Products/Release/ActionBar.app /Applications/
```

Or open `ActionBar.xcodeproj` in Xcode and build with Cmd+R. The project uses [XcodeGen](https://github.com/yonaskolb/XcodeGen) to generate `ActionBar.xcodeproj` from `project.yml`. The runtime app has zero external dependencies; the only SPM package is [ViewInspector](https://github.com/nalexn/ViewInspector), declared in `project.yml` for the `ActionBarTests` target only (SwiftUI view tests).

- **Apple Developer Team:** `9LA5969PJ2`
- **Code Signing:** Automatic, Hardened Runtime enabled
- **PAT type:** Fine-grained PAT with `Actions: Read and write` (needed for re-runs) + `Metadata: Read`; one token covers one owner

## Tests and contracts

- Tests: `xcodebuild -scheme ActionBar -destination 'platform=macOS' test` (target `ActionBarTests`). `FEATURE_AUDIT.md` is the canonical feature/test map; `MANUAL_QA.md` lists the few manual checks.
- Tests are hosted in ActionBar.app and share its keychain access group. `KeychainHelper` switches to a `.tests` service under XCTest; all Keychain access must go through it.
- `URL.openIfGitHub()` (`URL+GitHub.swift`) is the single gate for all GitHub link opening: `https` on `github.com` or a subdomain only.

## Key Patterns

- `fetchAllRuns()` returns `FetchResult` with partial results — failed repos are tracked separately, 404s (no Actions) are silently skipped
- Notifications only fire for runs that **transition** to completed (not on first load) — tracked via `completedRunIDs` set in `AppViewModel`
- PAT is stored in macOS Keychain, never in UserDefaults or on disk
- App Sandbox is enabled with outgoing network + keychain entitlements (`ActionBar.entitlements`)
- Conditional GETs: `GitHubService` caches ETag + payload per URL and sends `If-None-Match`; 304 responses reuse the cache and don't count against the rate limit
- `RunRowView` holds the view model as plain `let` (not `@ObservedObject`) — rows get per-run state via value props so unrelated `@Published` changes don't re-render them

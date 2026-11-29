# StetMobile Development

This directory contains the iOS app, keyboard extension, and Live Activity.

- Project: `StetMobile.xcodeproj` (scheme `StetMobile`).
- Build from repo root: `make ios-build` (uses stable Xcode per-command; bootstraps ignored runtime).
- Shared package code: `../Packages/StetEngine`.
- Shared visual code: `../StetVisuals`.
- Documentation index: [`docs/index.md`](../docs/index.md).
- Run formatting and SwiftLint from the monorepo root (`make lint`).
- Keep `.runtime/`, ONNX models, downloaded frameworks, and build products out of Git.

## TestFlight

Follow the repository's [local release artifact rule](../AGENTS.md#local-release-artifacts).
Build and export in a temporary directory. When App Store Connect confirms a
successful upload, record the accepted version and build number. Delete the
local `.xcarchive` and any exported `.ipa` copies for that delivery, including
Xcode Organizer copies. Apple can still be processing the build when it
confirms receipt.

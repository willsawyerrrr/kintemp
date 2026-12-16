# CLAUDE.md

## Repo purpose

An iOS 27 app (SwiftUI, XcodeGen) that connects to a ThermoCare Bluetooth
thermometer and emits temperature readings attributed to a thermometer profile.
HealthKit and CloudKit are out of scope for the Bluetooth layer; CloudKit
household sharing lives in `Core/` behind `HouseholdSync`.

## Layout

- `project.yml` — XcodeGen project; `Kintemp` app and
  `KintempTests` targets. The `.xcodeproj` is not committed.
- `Core/` — framework-free parsers and `ReadingAttributor` (pairing, clock
  offset, filter, dedupe), the `ThermometerClient` protocol, and the
  CoreBluetooth `CoreThermometerClient`.
- `App/` — SwiftUI app, `ReadingsModel`, `ReadingsView`, `Info.plist`.
- `App/Telemetry/` — platform's Swift telemetry template, copied verbatim;
  bootstrapped in `KintempApp.init` (namespace `kintemp`, service `ios`), which
  also reports MetricKit crashes and hangs. Log through `Log.bluetooth`,
  `Log.health`, `Log.cloudKit`; trace operations with
  `Telemetry.withScrubbedSpan` (`Telemetry.withCloudKitSpan` for CloudKit
  calls, `OperationSpan` across delegate callbacks; see
  `docs/architecture.md`). Never log or put in span names or attributes
  temperatures, raw thermometer bytes or profile names (health data). Error
  text can carry them (CloudKit record names encode temperatures): log errors
  with `error(_:cause:)`, never `error(_:error:)`, and never call
  `Telemetry.withSpan` directly, so only `exportDescription` (codes and counts)
  is exported.
- `grafana/` — the `ios` Grafana dashboard (platform's `grafana-service`
  module, HCP Terraform workspace `kintemp-grafana`); CI plans it on pull
  requests and applies it on merge. Never apply it locally.
- `Tests/` — Swift Testing suites with real captured fixtures.
- `docs/protocol.md` — the thermometer's GATT protocol and sync routine.
  `docs/architecture.md` — code structure.

## Rules

- The only thermometer write is the enabled-slot mask (`55 4E 00` + 14 bytes +
  `FF FF`) to the profile command characteristic `2A74`. Never write the select
  command (`55 00 PP FF FF`), the queue-pop characteristic or anything else:
  popping records also deletes the readings, and choosing who a reading is for
  stays on the thermometer.
- A change to the protocol or routine updates `docs/protocol.md` and
  `docs/architecture.md` in the same PR.
- Bundle ID is `dev.willsawyerrrr.kintemp`.
  `DEVELOPMENT_TEAM` comes from the mounted Apple Development env file;
  locally run
  `~/willsawyerrrr.dev/platform/main/scripts/load-env ~/willsawyerrrr.dev/.env.apple -- xcodegen generate`.

## Commands

- Tests: `DEVELOPMENT_TEAM= xcodegen generate`, then
  `xcodebuild test -scheme Kintemp -destination 'id=<simulator-udid>' CODE_SIGNING_ALLOWED=NO`
  (an iOS 27 or later simulator from `xcrun simctl list devices available`; names
  can repeat, so use the UDID).
- CI (`.github/workflows/ci.yml`) runs `pre-commit` and `ios` on `xcode-27`
  with Xcode 27.2 (`DEVELOPER_DIR`; also in `.xcode-version`; bump together).
  `grafana` plans `grafana/` on pull requests and applies it on `main`.
  `ios` picks an available iOS 27 or later iPhone simulator by UDID, creating
  one if none exists, and caches DerivedData with platform's `xcode-cache`
  action. The aggregate `CI Status` job `needs` every other job; add new jobs to
  it. `main`'s ruleset requires only `CI Status`.

## Deployment

`.github/workflows/deploy-ios.yml` calls the platform repo's `ios-testflight`
workflow on pushes to `main` touching `App/`, `Core/` or `project.yml`, and on
demand (`gh workflow run "Deploy iOS"`). It needs the `OP_SERVICE_ACCOUNT_TOKEN`
secret and the `OP_ENVIRONMENT_IDS` variable (`b5zkkwxuutlttwbrv5xhgojye4`, the
Apple Development Environment). The marketing version must match
`project.yml`'s `MARKETING_VERSION` (`0.1.0`).

## Conventions

Standard [willsawyerrrr.dev conventions](../../CLAUDE.md) apply.

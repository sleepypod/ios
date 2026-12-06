# sleepypod iOS

[![CI](https://github.com/sleepypod/ios/actions/workflows/contract-test.yml/badge.svg?branch=dev)](https://github.com/sleepypod/ios/actions/workflows/contract-test.yml)
[![codecov](https://codecov.io/gh/sleepypod/ios/branch/dev/graph/badge.svg)](https://codecov.io/gh/sleepypod/ios)
[![Release](https://img.shields.io/github/v/release/sleepypod/ios?sort=semver)](https://github.com/sleepypod/ios/releases/latest)
[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-iOS%2026%2B-lightgrey.svg)](#requirements)
[![Swift](https://img.shields.io/badge/swift-6.0-orange.svg)](#requirements)
[![Discord](https://img.shields.io/discord/1450213183653679205?logo=discord&logoColor=white&label=discord)](https://discord.gg/UMmv5R6MXa)

Native iOS app for controlling and monitoring your [sleepypod](https://github.com/sleepypod/core) — temperature control, sleep tracking, biometrics, and on-device analysis.

<p align="center">
  <img src="docs/images/temperature-control.png" width="280" alt="Temperature control" />
  <img src="docs/images/schedule.png" width="280" alt="Sleep schedule" />
  <img src="docs/images/sensors.png" width="280" alt="Sensor dashboard" />
</p>

<p align="center">
  <img src="docs/images/schedule-curves.gif" width="280" alt="Schedule curves" />
  <img src="docs/images/biometrics-sleep.gif" width="280" alt="Biometrics and sleep" />
  <img src="docs/images/discovery.gif" width="280" alt="Pod discovery" />
</p>

<p align="center">
  <img src="docs/images/status-services.gif" width="280" alt="Status and services" />
  <img src="docs/images/services-detail.gif" width="280" alt="Service details" />
</p>

<p align="center">
  <a href="https://discord.gg/UMmv5R6MXa">Discord</a> · <a href="https://github.com/sleepypod/ios/issues">Issues</a> · <a href="#setup">Setup</a>
</p>

---

## Features

### Temperature Control
- Radial dial with 1°F granularity and drag-to-set
- Ambient glow that pulses and changes color based on heating/cooling intensity
- Side selector with link mode (control both sides together)
- User profile with default side preference

### Biometrics
- Real-time heart rate, HRV, and breathing rate charts
- Interactive tap-to-inspect with zone annotations (resting/normal/elevated)
- On-device sleep stage classification (rule-based, Core ML ready)
- Sleep quality scoring based on stage distribution
- Raw data export to CSV
- Outlier filtering and data smoothing

### Scheduling
- Temperature curve editor with per-phase +/- controls
- AI-generated sleep curves with "use now" shortcut
- Alarm and bedtime time pickers
- Power schedule toggle
- Day-of-week and side selection
- Profile presets (Cool, Balanced, Warm)

### Status & Monitoring
- Service health dashboard with expandable categories
- Real-time wifi signal, water level, calibration status
- Sensor calibration per side (capacitance, piezo, temperature)
- On-device ML model inventory
- Internet access toggle (iptables firewall control)
- System log viewer (journalctl)
- mDNS network discovery

### Apple Watch
- Bed control: set the target with the Digital Crown, turn a side on or off, and pick left, right or both sides
- Alarm screen: stop or snooze a vibrating alarm with one tap
- Movement recorder: records wrist movement every night around your usual sleep and sends it to the iPhone in the morning on its own; turn that off under **Watch movement** in the iPhone app. To record by hand, tap **Movement** (top right of the bed screen) or swipe up, set the length with the Crown and tap **Record**; **Bed** (top left) leads back. The Movement button turns red while a recording runs
- Send to pod: a night that hasn't gone on its own, such as with nightly recording off, takes one tap in the morning to send its wrist movement and Apple Health readings to the pod through the iPhone

<p align="center">
  <img src="docs/images/watch-bed.png" width="180" alt="Watch bed control" />
  <img src="docs/images/watch-movement.png" width="180" alt="Watch movement recorder" />
  <img src="docs/images/watch-recording.png" width="180" alt="Watch recording in progress" />
  <img src="docs/images/watch-send.png" width="180" alt="Watch send to pod" />
  <img src="docs/images/watch-alarm.png" width="180" alt="Watch alarm" />
</p>

### Connection
- Automatic mDNS discovery (`_sleepypod._tcp`)
- Step-by-step connection progress UI
- Manual IP override fallback
- 10-second polling with pull-to-refresh

---

## Architecture

```text
SleepypodProtocol          <- shared interface for all backends
├── FreeSleepClient        <- legacy free-sleep REST API
└── SleepypodCoreClient    <- sleepypod-core tRPC API

DeviceManager              <- temperature, power, polling
ScheduleManager            <- schedules, alarms
StatusManager              <- service health, server status
SettingsManager            <- device config, timezone, temp format
MetricsManager             <- sleep records, vitals, movement
PodDiscovery               <- mDNS/Bonjour network discovery
SleepAnalyzer              <- on-device sleep stage classification
UserProfile                <- local user preferences
```

Any backend conforms to `SleepypodProtocol` and the entire app works — no view changes needed.

---

## Requirements

- iOS 26.0+
- Xcode 26+
- Swift 6.0
- A sleepypod on the local network

## Setup

```bash
# Clone
git clone https://github.com/sleepypod/ios.git
cd ios

# Install dependencies
npm install

# Generate Xcode project (requires XcodeGen)
brew install xcodegen
xcodegen generate

# Open in Xcode
open Sleepypod.xcodeproj
```

### Build & Deploy

```bash
# Build for device
xcodebuild -scheme Sleepypod -destination 'platform=iOS,name=YOUR_DEVICE' \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID build

# Install via devicectl
xcrun devicectl device install app --device DEVICE_ID \
  ~/Library/Developer/Xcode/DerivedData/Sleepypod-*/Build/Products/Debug-iphoneos/Sleepypod.app
```

### Lint

```bash
# Check (same as CI)
npm run lint

# Auto-fix + check
npm run lint:fix
```

Requires SwiftLint: `brew install swiftlint`

### API Spec Sync

```bash
# Fetch the latest OpenAPI spec from a running pod
./scripts/sync-api-spec.sh 192.168.1.88
```

---

## Contract Testing

Every PR runs contract tests that validate iOS model types against the live sleepypod-core API:

1. Starts a sleepypod-core dev server
2. Snapshots tRPC endpoint responses
3. Decodes with Swift model types
4. Fails if any model change breaks API compatibility

Also runs daily to catch core-side drift.

```bash
# Run locally
cd contract-tests && swift test
```

---

## CI

All checks run on every PR and must pass before merge:

| Job | Runner | What it does |
|-----|--------|-------------|
| **build** | `macos-26` | `xcodebuild build` — catches compile errors |
| **lint** | `macos-15` | SwiftLint — enforces code style |
| **contract-test** | `macos-15` | Validates models against live core API |

---

## Project Structure

```text
Sleepypod/
├── Models/           # Codable types (dual-format: free-sleep + core)
├── Networking/       # API clients, protocol, endpoints
├── Services/         # Managers, discovery, ML analyzer, logging
├── Views/
│   ├── Temp/         # Temperature dial, controls, side selector
│   ├── Schedule/     # Schedule editor, phase blocks, day selector
│   ├── Data/         # Health screen, charts, raw data export
│   ├── Status/       # Service health, calibration, logs, network
│   └── Settings/     # Device settings, tap gestures
├── openapi.json      # Committed API spec
└── Info.plist        # Bonjour service type
```

---

## Documentation

- [Health Vitals Science](docs/health-vitals-science.md) — measurement principles, normal ranges, filtering, and references

### Architecture Decision Records

- [ADR-001](docs/adr/001-protocol-abstraction.md) — Protocol abstraction for multi-backend support
- [ADR-002](docs/adr/002-mdns-discovery.md) — mDNS/Bonjour for pod discovery
- [ADR-003](docs/adr/003-contract-testing.md) — Contract testing between iOS and core
- [ADR-004](docs/adr/004-on-device-ml.md) — On-device sleep analysis with Core ML
- [ADR-005](docs/adr/005-dual-format-models.md) — Dual-format Decodable models

---

## Support

Need help? Join the [Discord](https://discord.gg/UMmv5R6MXa) or [open an issue](https://github.com/sleepypod/ios/issues).

## Related

- [sleepypod/core](https://github.com/sleepypod/core) — server for pod hardware control, scheduling, biometrics processing, and API

## License

[AGPL-3.0](LICENSE). The app is free; build it yourself from this source or install it from the App Store.

**App Store exception.** The copyright holder (Jonathan Ng) also distributes compiled builds of sleepypod through Apple's App Store and TestFlight under Apple's terms, which the Free Software Foundation considers incompatible with the AGPL. This is permitted because the copyright holder grants it; it does not change the licence of the source, and it does not extend to anyone else's App Store builds. Contributors agree to the same grant for their changes — see [CONTRIBUTING.md](CONTRIBUTING.md).

The bundled IBM Plex Mono fonts are under the [SIL Open Font License 1.1](Sleepypod/Resources/Fonts/OFL.txt).

The experimental sleep-stage model (`Sleepypod/Resources/StageModel/`) was trained on "Motion and heart rate from a wrist-worn wearable and labeled sleep from polysomnography" (Walch, 2019, PhysioNet, [doi:10.13026/hmhs-py35](https://doi.org/10.13026/hmhs-py35)) under the [Open Data Commons Attribution License 1.0](https://opendatacommons.org/licenses/by/1-0/). Its method follows [ojwalch/sleep_classifiers](https://github.com/ojwalch/sleep_classifiers) (MIT); no code from it is included. There are no other third-party components.

sleepypod is an independent project, not affiliated with, endorsed by, or sponsored by Eight Sleep, Inc. Eight Sleep and Pod are trademarks of Eight Sleep, Inc., named only to identify compatible hardware.

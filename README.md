# FDBase iOS

Official pure-native **iOS (Swift 6 + SwiftUI)** client for **[FDBase](https://github.com/fdbase/fdbase)**, built on **Tone UI v1.3 (`TN-BRAND-111`)** and the FDBase L2 OpenAPI 3.1 + SSE + L1 Tone IR contracts. Sibling pure-native Android client lives in **[`fdbase/android`](https://github.com/fdbase/android)**.

## Architecture Overview

```text
+--------------------------------------------------+
|     Pure Native iOS (github.com/fdbase/ios)      |
|  - Swift 6 (Strict Concurrency, warnings=errors) |
|  - SwiftUI + Swift Charts + G² Continuous Corners|
|  - ToneUI v1.3 (Solid-First, Display P3 + sRGB)  |
|  - 14 L1 Tone IR Blocks + 9 Native Charts        |
|  - Keychain + SPKI Pinning + ASWebAuthentication |
|  - URLSession.bytes SSE + SQLite WAL Cache       |
+------------------------+-------------------------+
                         |
       contracts/ (locked to fdbase/fdbase SSOT)
                         |
     HTTPS / SPKI Pinning + OIDC PKCE + SSE + fdb://
                         v
+--------------------------------------------------+
|      FDBase Control Plane (fdbase/fdbase)        |
|      Go static binary + Standard PG17            |
+--------------------------------------------------+
```

## Key Design Principles

- **100% Pure Native Swift 6 + SwiftUI**: No React Native, Flutter, or WebView shells for core workflows. Enforces Swift 6 strict concurrency, native ProMotion spring motion, Display P3 wide color, Dynamic Type, VoiceOver, and CJK IME ergonomics.
- **Zero Embedded Database / Zero Docker**: Never embeds PostgreSQL or Docker. Local SQLite WAL (`FDBPersistence`) acts solely as a per-server offline cache and idempotent outbox synchronized with `fdbased`.
- **Upstream Contract SSOT Lock**: [`contracts/tone-tokens.json`](contracts/tone-tokens.json), [`contracts/tone-ir-golden.json`](contracts/tone-ir-golden.json), and [`contracts/diagnostics-redaction-golden.json`](contracts/diagnostics-redaction-golden.json) are synced from `fdbase/fdbase:docs/contracts/mobile/` and verified via SHA-256 checksums in [`contracts/upstream-lock.json`](contracts/upstream-lock.json).
- **Deterministic Tone UI v1.3 Codegen**: `python3 scripts/generate-tone-tokens.py` deterministically generates [`contracts/generated/ToneTokens.swift`](contracts/generated/ToneTokens.swift) and syncs [`Sources/ToneUI/Generated/ToneTokens.swift`](Sources/ToneUI/Generated/ToneTokens.swift), checked in CI against drift.
- **Native L1 Tone IR & Hardware-Backed Security**: Renders all **14 L1 Tone IR block kinds** and **9 chart kinds**, degrades non-mobile `ui-manifest` slots cleanly, supports multi-server onboarding via `fdb://pair` and `/api/v1/capabilities`, OIDC PKCE (`ASWebAuthenticationSession`), Keychain storage (`AfterFirstUnlockThisDeviceOnly`), and private-LAN SPKI certificate pinning.

## Documentation & Constitutions

| Document | Purpose |
| --- | --- |
| [AGENTS.md](AGENTS.md) | Concise AI-Native execution constitution & hard redlines |
| [docs/IOS_CONSTITUTION.md](docs/IOS_CONSTITUTION.md) | Pure-native iOS engineering constitution (Swift 6, SwiftUI, SwiftPM DAG, `TONE-IOS-001..012`) |
| [docs/MOBILE_ARCHITECTURE.md](docs/MOBILE_ARCHITECTURE.md) | FDBase L2 OpenAPI/SSE contract inventory, security & upstream SSOT parity model |
| [docs/TONE_UI_MOBILE_SPEC.md](docs/TONE_UI_MOBILE_SPEC.md) | Tone UI v1.3 (`TN-BRAND-111`) native SwiftUI token mapping, 14+9 Tone IR spec & static rules |

## Repository Layout

```text
.
├── Package.swift                               # Swift 6 multi-target DAG (14 library targets + tests)
├── FDBase.xcodeproj/                           # Thin Xcode iOS host shell referencing local Package.swift
├── App/                                        # @main FDBaseApp, Info.plist (fdb:// + ATS), PrivacyInfo.xcprivacy
├── Sources/
│   ├── FDBCore/                                # Layer 0: Foundation-only models, HumanError, fdb:// routing
│   ├── ToneUI/                                 # Layer 0: Pure Tone UI v1.3 SwiftUI design system
│   ├── ToneIR/                                 # Layer 2: 14 L1 Tone IR blocks + 9 charts + ui-manifest degrader
│   ├── FDBSecurity/                            # Layer 1: Keychain, SPKI pinning, OIDC PKCE, SafeLogger
│   ├── FDBNetworking/                          # Layer 1: URLSession L2 client, capabilities, native SSE
│   ├── FDBPersistence/                         # Layer 1: Per-server SQLite WAL cache & outbox guard
│   ├── FDBDiagnostics/                         # Layer 1: ADR-0009 MetricKit crash capture & redaction
│   ├── Feature{Onboarding,Hub,Chat,Approvals,Spaces,Settings}/  # Layer 3: Strictly isolated vertical features
│   └── FDBAppShell/                            # Layer 4: Thin composition root & fdb:// router
├── Tests/ & UITests/                           # Swift Testing contract suites & Simulator UI tests
├── contracts/
│   ├── tone-tokens.json                        # Tone UI v1.3 semantic token SSOT (Light + Dark, sRGB/P3)
│   ├── tone-ir-golden.json                     # L1 Tone IR golden fixtures (14 blocks + 9 charts + platforms)
│   ├── diagnostics-redaction-golden.json       # ADR-0009 cross-platform redaction golden vectors
│   ├── upstream-lock.json                      # Pinned fdbase/fdbase commit SHA + SHA-256 contract checksums
│   └── generated/ToneTokens.swift              # Deterministically generated Swift 6 Sendable tokens
├── docs/                                       # iOS constitution, mobile architecture & Tone UI spec
├── scripts/
│   ├── generate-tone-tokens.py                 # Stdlib-only Swift token generator (--check supported)
│   ├── test_generate_tone_tokens.py            # Unit tests for deterministic token generation
│   ├── check-ios-constitution.py               # Swift 6 DAG, token parity, TONE-IOS-001..012 & manifest gate
│   └── check-ios-repo.py                       # Unified repo hygiene, upstream lock, constitution & CI gate
├── VERSION                                     # Independent iOS release semver
└── .github/workflows/ci.yml                    # SHA-pinned pure iOS CI (hygiene + macOS Xcode + CI Gate)
```

## Local Verification

```bash
# Verify deterministic Swift Tone UI token generation (zero drift)
python3 scripts/generate-tone-tokens.py --check

# Run token codegen unit tests
python3 -m unittest scripts/test_generate_tone_tokens.py -v

# Run full repository hygiene, upstream lock, constitution, DAG & TONE-IOS-001..012 gate
python3 scripts/check-ios-repo.py

# Run all Swift 6 package unit & contract tests (warnings-as-errors)
swift test --disable-index-store --parallel -Xswiftc -warnings-as-errors

# Build thin iOS Simulator app shell
xcodebuild build \
  -project FDBase.xcodeproj \
  -scheme FDBase \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .derived-data \
  ONLY_ACTIVE_ARCH=YES \
  COMPILER_INDEX_STORE_ENABLE=NO \
  CODE_SIGNING_ALLOWED=NO \
  -quiet
```

## FDBase Open-Source Ecosystem

| Repository | Role |
| :--- | :--- |
| [`fdbase/fdbase`](https://github.com/fdbase/fdbase) | Core Go control plane, L1/L2 open protocols, 19 built-in L3 modules, Web Studio, `extsdk` & upstream mobile contract SSOT |
| [`fdbase/desktop`](https://github.com/fdbase/desktop) | Cross-platform Electron thin shell (`< 3,000 LOC`) + native Rust `edge/` daemon (zero embedded PG17/Docker) |
| **`fdbase/ios`** *(this repo)* | Pure-native iOS (Swift 6 + SwiftUI) client with Tone UI v1.3 & 14+9 L1 Tone IR |
| [`fdbase/android`](https://github.com/fdbase/android) | Pure-native Android (Kotlin 2 + Jetpack Compose) client with Tone UI v1.3 & 14+9 L1 Tone IR |
| [`fdbase/plugins`](https://github.com/fdbase/plugins) | Official Gold-certified cloud code plugins (7 IM channels & 3 enterprise KB connectors) |
| [`fdbase/templates`](https://github.com/fdbase/templates) | Official zero-code industry templates & pure-JSON OKLCH Tone UI v1.3 themes |
| [`fdbase/registry`](https://github.com/fdbase/registry) | Ed25519-signed ecosystem catalog (`https://fdbase.com/registry/index.json`) |
| [`fdbase/site`](https://github.com/fdbase/site) | Official website (`https://fdbase.com`) & Cloudflare R2 edge gateway (`/releases/*` & `/registry/*`) |

## License

Licensed under the **[FDBase Open Source License](LICENSE)** (Apache License 2.0 with Additional Conditions) by **Ningbo Xinghe Chuangzhi Technology Co., Ltd. (宁波星核创智科技有限公司)**. Free for personal use, single-organization internal deployment, and single-client delivery with official branding preserved; white-labeling, multi-tenant SaaS hosting, or OEM repackaging requires a [Commercial License](COMMERCIAL_LICENSE.md). See [TRADEMARK.md](TRADEMARK.md) and [NOTICE](NOTICE).

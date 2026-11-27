# KRYOS SIGNAL — Master Architecture & Quantitative Engineering Specification (v1.4)

## 1. Identity & Packaging
- **Display Name:** Kryos Signal
- **Target / Scheme / Product:** `KryosSignal`
- **Bundle Identifier:** `com.kryossignal.quant.ios`
- **Platform:** Native Swift 6.0 (`SWIFT_STRICT_CONCURRENCY = complete`), SwiftUI, iOS 17.0–26.x
- **Dependencies:** `GRDB.swift` (v7.x, static `GRDB`), `LightweightChartsIOS` (v5.1.0, static `LightweightCharts`). Zero nested dynamic frameworks, zero App Extensions (`PlugIns/`).
- **CI Output:** `KryosSignal-unsigned.ipa` built on `macos-26` via XcodeGen + LiveContainer Audit Gate.

## 2. Non-Trading Firewall
Kryos Signal is strictly a passive quantitative telemetry, risk-discipline, and signal-audit terminal. It NEVER synthesizes clicks on Call/Put buttons, NEVER edits stake inputs, and NEVER injects or mutates outbound order, stake, or purchase WebSocket frames.

## 3. Architecture Overview
- **Protocol & Ingestion:** Passive `WKContentWorld.page` WebSocket observer (`WebSocketSniffer.js`) with stateful `451-` FIFO binary frame binding, full `instruments/list` parsing, per-selected-pair demultiplexing, and fail-closed `TelemetryHealthMonitor`.
- **Clock & Expiry:** Hampel Min-Delay Upper Envelope clock synchronizer (`CLOCK_MONOTONIC` anchored) + runtime `verifiedExpirySlots` resolver with 1m 30s purchase-lockout enforcement and FX rollover suppression.
- **Quantitative Signal Engine:** Strictly causal `Accelerate`/`vDSP` indicators, EWMA volatility Pin-Risk kill-switch, Variogram `H(2)` + Lo–MacKinlay `VR(4)/Z*(4)` + Dreiss `CHOP(14)` regime classifier, causal 2-state Kalman Filter + 50-bar OU AR(1) half-life matcher, Live (`1m/5m` scalper + `30m/1h` 3-bar delayed SMC) and OTC (`1m/5m` exhaustion fade + drift continuation) engines, OTC Toxic Pair Radar (with 5-pt payout compression override + flat-vs-in-trade L5R forensics), OTC Crowd-Trap Shield, Beta-Binomial shrinkage calibration, pooled Holm–Bonferroni FWER, Arming FSM with Late-Tick Slippage Cancel Guard, and 9-currency + 60-bar `vDSP` Exposure Correlation Guard.
- **Persistence & Risk:** 4 physically isolated GRDB 7 WAL pools (`market_candles`, `shadow_signals`, `ledger_real`, `ledger_demo`) in `Library/Application Support/Database/`, phantom-typed `LedgerStore<Mode>`, 5-state `SessionRiskGuard` with Quarter-Kelly <= 2% and >1.35x anti-Martingale breaker, Triple-Anchor tamper-resistant `LockoutAnchor`, `ExecutionLagProfiler` (Reflex Fatigue Guard), and `DisciplineAuditor` ("Discipline Tax").
- **Strategy Lab:** Lock-free GRDB snapshot replay, purged/embargoed cross-symbol Walk-Forward engine, Insufficient Data hard gate (`N < 200`), Politis–Romano Stationary Block Bootstrap (`Xoshiro256StarStar`), and 24x7 UTC Golden Hours vs. Kill Zones Sapphire Heatmap.
- **UI, PiP & Thermal:** Arctic Glass & Sapphire design system (zero idle animations), single `GlassEffectContainer` on iOS 26+ with thermal flat fallback, persistent `WKWebView` Split-Deck with 2px luminous peripheral bezel, app-lifetime 480x270 IOSurface PiP HUD, serialized 4-observer `AudioLifecycleCoordinator`, `CHHapticEngine` + in-memory synthesized earcons, and 4-tier `ThermalBudgetMonitor`.

import Foundation

/// Fail-closed telemetry health monitor.
/// - Disables all signals if `instruments/list` fails structural validation or times out > 60s after auth.
/// - Switches to `.riskGuardBlind` if Real-mode `orders/opened` or `orders/close` telemetry fails.
public actor TelemetryHealthMonitor: TelemetryHealthMonitoring {
    private var state: TelemetryHealthState = .healthy
    private var authenticatedAtMonotonicSec: Double?
    private var lastValidInstrumentsAtMonotonicSec: Double?
    private let instrumentsTimeoutSec: Double

    public init(instrumentsTimeoutSec: Double = 60.0) {
        self.instrumentsTimeoutSec = instrumentsTimeoutSec
    }

    public func currentState() -> TelemetryHealthState {
        state
    }

    public func recordAuthenticated(at monotonicSec: Double) {
        authenticatedAtMonotonicSec = monotonicSec
    }

    public func recordValidInstrumentsList(at monotonicSec: Double) {
        lastValidInstrumentsAtMonotonicSec = monotonicSec
        if case .signalsDisabled = state {
            state = .healthy
        }
    }

    public func recordInstrumentsSchemaFailure(_ reason: String) {
        state = .signalsDisabled(reason: "Instruments schema failure: \(reason)")
    }

    public func recordOrderTelemetryFailure(_ reason: String, isDemo: Bool) {
        guard !isDemo else { return }
        if case .signalsDisabled = state {
            return
        }
        state = .riskGuardBlind(reason: "Order Telemetry Degraded — \(reason)")
    }

    public func clearRiskGuardBlind() {
        if case .riskGuardBlind = state {
            state = .healthy
        }
    }

    public func evaluateTimeout(nowMonotonicSec: Double, isAuthenticated: Bool) -> TelemetryHealthState {
        guard isAuthenticated else { return state }
        if authenticatedAtMonotonicSec == nil {
            authenticatedAtMonotonicSec = nowMonotonicSec
        }
        if lastValidInstrumentsAtMonotonicSec == nil,
           let authAt = authenticatedAtMonotonicSec,
           (nowMonotonicSec - authAt) > instrumentsTimeoutSec {
            state = .signalsDisabled(reason: "No valid instruments/list received within \(Int(instrumentsTimeoutSec))s of authentication")
        }
        return state
    }
}

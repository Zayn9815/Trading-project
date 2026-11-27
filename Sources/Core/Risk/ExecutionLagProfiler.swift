import Foundation

public struct ExecutionLagSample: Sendable, Equatable {
    public let orderID: String
    public let symbol: String
    public let direction: TradeDirection
    public let personalTapLagMs: Double
    public let personalEntrySlippage: Double
}

public struct ReflexFatigueStatus: Sendable, Equatable {
    public let medianTapLagSeconds: Double?
    public let rolling5LagMs: Double?
    public let sessionBaselineLagMs: Double?
    public let isReflexDriftActive: Bool
    public let advisoryBanner: String?
}

/// v1.4 Personal Execution Reflex & Tap-Lag Fingerprinter.
/// Measures personal tap lag (`order.openTime - signal.confirmedServerTime`) and slippage on passive fills
/// arriving within 15s of a CONFIRMED signal, feeds real median lag to Strategy Lab, and triggers
/// a subtle Reflex Drift advisory when rolling 5-trade lag exceeds `sessionBaseline + 400 ms`.
public actor ExecutionLagProfiler {
    private struct RecentConfirmed {
        let symbol: String
        let direction: TradeDirection
        let confirmedServerTime: TimeInterval
        let entryReferencePrice: Double
    }

    private var recentConfirmed: [RecentConfirmed] = []
    private var samples: [ExecutionLagSample] = []
    private var sessionBaselineLagMs: Double?

    public init() {}

    public func noteConfirmedSignal(
        symbol: String,
        direction: TradeDirection,
        confirmedServerTime: TimeInterval,
        entryReferencePrice: Double
    ) {
        recentConfirmed.append(RecentConfirmed(
            symbol: symbol,
            direction: direction,
            confirmedServerTime: confirmedServerTime,
            entryReferencePrice: entryReferencePrice
        ))
        if recentConfirmed.count > 20 {
            recentConfirmed.removeFirst(recentConfirmed.count - 20)
        }
    }

    /// Matches an incoming passive `orders/opened` event within 15s of a CONFIRMED signal.
    public func recordPassiveOrderOpened(
        orderID: String,
        symbol: String,
        direction: TradeDirection,
        orderOpenTime: TimeInterval,
        orderEntryPrice: Double
    ) -> ExecutionLagSample? {
        guard let match = recentConfirmed.reversed().first(where: {
            $0.symbol == symbol &&
            $0.direction == direction &&
            orderOpenTime >= $0.confirmedServerTime &&
            (orderOpenTime - $0.confirmedServerTime) <= 15.0
        }) else {
            return nil
        }

        let lagMs = (orderOpenTime - match.confirmedServerTime) * 1000.0
        let slippage = direction.sign * (orderEntryPrice - match.entryReferencePrice)
        let sample = ExecutionLagSample(
            orderID: orderID,
            symbol: symbol,
            direction: direction,
            personalTapLagMs: lagMs,
            personalEntrySlippage: slippage
        )
        samples.append(sample)

        // Establish session baseline from first 5 trades (or median of initial samples)
        if sessionBaselineLagMs == nil && samples.count >= 3 {
            let initLags = samples.prefix(5).map(\.personalTapLagMs).sorted()
            sessionBaselineLagMs = initLags[initLags.count / 2]
        }

        return sample
    }

    public func medianPersonalTapLagSeconds() -> Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.map(\.personalTapLagMs).sorted()
        let mid = sorted.count / 2
        let medMs = sorted.count % 2 == 1 ? sorted[mid] : 0.5 * (sorted[mid - 1] + sorted[mid])
        return medMs / 1000.0
    }

    public func reflexStatus() -> ReflexFatigueStatus {
        let medSec = medianPersonalTapLagSeconds()
        guard samples.count >= 5, let baseline = sessionBaselineLagMs else {
            return ReflexFatigueStatus(
                medianTapLagSeconds: medSec,
                rolling5LagMs: nil,
                sessionBaselineLagMs: sessionBaselineLagMs,
                isReflexDriftActive: false,
                advisoryBanner: nil
            )
        }

        let last5 = samples.suffix(5).map(\.personalTapLagMs)
        let rolling5Avg = last5.reduce(0, +) / Double(last5.count)
        let drift = (rolling5Avg - baseline) > 400.0
        return ReflexFatigueStatus(
            medianTapLagSeconds: medSec,
            rolling5LagMs: rolling5Avg,
            sessionBaselineLagMs: baseline,
            isReflexDriftActive: drift,
            advisoryBanner: drift ? "Reflex Drift +400ms — Prefer 5m+" : nil
        )
    }
}

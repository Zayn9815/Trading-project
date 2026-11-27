import Foundation

public struct DisciplineTaxReport: Sendable, Equatable {
    public let systemFollowedCount: Int
    public let systemFollowedWins: Int
    public let systemFollowedPnL: Double
    public let offSignalFOMOCount: Int
    public let offSignalFOMOWins: Int
    public let offSignalFOMOPnL: Double
    public let hesitationMissCount: Int
    public let netDisciplineTaxDollars: Double

    public var followedWinRate: Double {
        systemFollowedCount > 0 ? Double(systemFollowedWins) / Double(systemFollowedCount) : 0.0
    }

    public var offSignalWinRate: Double {
        offSignalFOMOCount > 0 ? Double(offSignalFOMOWins) / Double(offSignalFOMOCount) : 0.0
    }
}

/// v1.4 Ghost Mirror "Discipline Tax" Auditor.
/// Read-only cross-pool join in Swift (never merges or mutates `shadow_signals.sqlite`):
/// classifies every settled passive fill as System-Followed vs. Off-Signal FOMO, plus Hesitation Misses.
public struct DisciplineAuditor: Sendable {
    public init() {}

    public static func audit(
        settledFills: [PassiveFillRecord],
        shadowSignals: [ShadowSignalRecord],
        matchWindowSeconds: TimeInterval = 35.0
    ) -> DisciplineTaxReport {
        var followedCount = 0
        var followedWins = 0
        var followedPnL = 0.0

        var fomoCount = 0
        var fomoWins = 0
        var fomoPnL = 0.0

        var matchedSignalIDs: Set<String> = []

        for fill in settledFills {
            let pnl = fill.profit ?? 0.0
            let isWin = fill.isWin ?? (pnl > 0)

            let matchingSignal = shadowSignals.first { sig in
                sig.symbol == fill.symbol &&
                sig.direction == fill.direction &&
                abs(fill.openTime - sig.createdAt) <= matchWindowSeconds
            }

            if let matched = matchingSignal {
                matchedSignalIDs.insert(matched.id)
                followedCount += 1
                if isWin { followedWins += 1 }
                followedPnL += pnl
            } else {
                fomoCount += 1
                if isWin { fomoWins += 1 }
                fomoPnL += pnl
            }
        }

        // Hesitation Miss: CONFIRMED winning signal with no matching passive fill
        let hesitationMisses = shadowSignals.filter { sig in
            sig.outcome == "win" && !matchedSignalIDs.contains(sig.id)
        }.count

        // Net Discipline Tax: money lost (or foregone) from off-signal FOMO trades
        let disciplineTax = fomoPnL < 0 ? abs(fomoPnL) : 0.0

        return DisciplineTaxReport(
            systemFollowedCount: followedCount,
            systemFollowedWins: followedWins,
            systemFollowedPnL: followedPnL,
            offSignalFOMOCount: fomoCount,
            offSignalFOMOWins: fomoWins,
            offSignalFOMOPnL: fomoPnL,
            hesitationMissCount: hesitationMisses,
            netDisciplineTaxDollars: disciplineTax
        )
    }
}

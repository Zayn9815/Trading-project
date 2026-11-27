import Foundation
import GRDB

public struct ShadowSignalRecord: Sendable, Equatable {
    public let id: String
    public let symbol: String
    public let direction: TradeDirection
    public let candleOpenTime: TimeInterval
    public let targetExpiryTime: TimeInterval
    public let entryPrice: Double
    public let outcome: String?
    public let createdAt: TimeInterval
}

public actor ShadowSignalStore: ShadowSignalStoring {
    private let pool: DatabasePool
    private var selectedSymbolsForHolm: Set<String> = []

    public init(pool: DatabasePool) {
        self.pool = pool
    }

    public func updateSelectedSymbolsForHolm(_ symbols: Set<String>) {
        selectedSymbolsForHolm = symbols
    }

    public func recordLabPromotionResult(
        pooledKey: PooledStrategyKey,
        passedDemoGate: Bool,
        oosWinRate: Double,
        oosTrades: Int
    ) throws {
        try pool.write { db in
            let existingStatus = try String.fetchOne(
                db,
                sql: "SELECT promotion_status FROM pooled_promotions WHERE pooled_key = ?",
                arguments: [pooledKey.storageKey]
            )
            let newStatus: StrategyPromotionStatus
            if existingStatus == StrategyPromotionStatus.realEligible.rawValue {
                newStatus = .realEligible
            } else if passedDemoGate {
                newStatus = .demoForwardTesting
            } else {
                newStatus = .shadowOnly
            }
            try db.execute(
                sql: """
                INSERT INTO pooled_promotions (pooled_key, promotion_status, lab_oos_win_rate, lab_oos_trades, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(pooled_key) DO UPDATE SET
                    promotion_status = excluded.promotion_status,
                    lab_oos_win_rate = excluded.lab_oos_win_rate,
                    lab_oos_trades = excluded.lab_oos_trades,
                    updated_at = excluded.updated_at
                """,
                arguments: [pooledKey.storageKey, newStatus.rawValue, oosWinRate, oosTrades, Date().timeIntervalSince1970]
            )
        }
    }

    public func recordSignal(_ signal: SignalCandidate) throws {
        let pooledKey = signal.bucket.pooledKey.storageKey
        let bucketKey = signal.bucket.storageKey
        try pool.write { db in
            let isCooling = (try Int.fetchOne(
                db,
                sql: "SELECT is_cooling_down FROM pooled_promotions WHERE pooled_key = ?",
                arguments: [pooledKey]
            )) ?? 0

            try db.execute(
                sql: """
                INSERT OR REPLACE INTO shadow_signals (
                    id, pooled_key, bucket_key, symbol, market_kind, signal_tf_sec, expiry_horizon_sec,
                    strategy_id, entry_mode, direction, candle_open_time, target_expiry_time,
                    entry_price, payout_decimal, was_quarantined_shadow, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    signal.id.uuidString, pooledKey, bucketKey, signal.bucket.symbol,
                    signal.bucket.marketKind.rawValue, signal.bucket.signalTimeframe.rawValue,
                    signal.bucket.expiryHorizon.rawValue, signal.bucket.strategyID.rawValue,
                    signal.entryMode.rawValue, signal.direction.rawValue,
                    signal.candleOpenTime, signal.targetExpiryTime,
                    signal.entryReferencePrice, signal.payoutDecimal, isCooling,
                    Date().timeIntervalSince1970
                ]
            )
        }
    }

    public func updateLag1sPrice(signalID: UUID, priceLag1s: Double) throws {
        try pool.write { db in
            try db.execute(
                sql: "UPDATE shadow_signals SET price_lag_1s = ? WHERE id = ?",
                arguments: [priceLag1s, signalID.uuidString]
            )
        }
    }

    public func recordIntrabarCloseCheck(signalID: UUID, stillHeldAtCandleClose: Bool) throws {
        try pool.write { db in
            try db.execute(
                sql: "UPDATE shadow_signals SET intrabar_held_at_close = ? WHERE id = ?",
                arguments: [stillHeldAtCandleClose ? 1 : 0, signalID.uuidString]
            )
        }
    }

    public func gradeExpiredSignals(symbol: String, expiryTime: TimeInterval, closePrice: Double) throws {
        try pool.write { db in
            let pending = try Row.fetchAll(
                db,
                sql: """
                SELECT id, direction, entry_price, price_lag_1s, pooled_key
                FROM shadow_signals
                WHERE symbol = ? AND outcome IS NULL AND target_expiry_time <= ?
                """,
                arguments: [symbol, expiryTime]
            )

            var touchedPooledKeys: Set<String> = []
            for row in pending {
                let id: String = row["id"]
                let dirRaw: String = row["direction"]
                let dir = TradeDirection(rawValue: dirRaw) ?? .call
                let entry: Double = row["entry_price"]
                let lag1: Double? = row["price_lag_1s"]
                let pooledKey: String = row["pooled_key"]
                touchedPooledKeys.insert(pooledKey)

                let outcome = Self.gradeDirection(dir, entry: entry, close: closePrice)
                let outcomeLag1 = lag1.map { Self.gradeDirection(dir, entry: $0, close: closePrice) }

                try db.execute(
                    sql: "UPDATE shadow_signals SET close_price = ?, outcome = ?, outcome_lag_1s = ? WHERE id = ?",
                    arguments: [closePrice, outcome, outcomeLag1, id]
                )
            }

            for pKey in touchedPooledKeys {
                try Self.updateQuarantineStatus(db: db, pooledKey: pKey)
            }
        }
    }

    public func pooledCalibrationStats(for key: PooledStrategyKey) throws -> PooledCalibrationStats {
        try pool.read { db in
            try Self.computePooledStats(db: db, key: key)
        }
    }

    public func symbolBreakdownStats(for bucket: StrategyBucketKey) throws -> SymbolBreakdownStats {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT outcome, intrabar_held_at_close
                FROM shadow_signals
                WHERE bucket_key = ? AND outcome IN ('win', 'loss')
                ORDER BY target_expiry_time ASC
                """,
                arguments: [bucket.storageKey]
            )
            let total = rows.count
            let wins = rows.filter { ($0["outcome"] as String?) == "win" }.count
            let trailing = rows.suffix(20)
            let tWins = trailing.filter { ($0["outcome"] as String?) == "win" }.count

            let intrabarRows = try Row.fetchAll(
                db,
                sql: "SELECT intrabar_held_at_close FROM shadow_signals WHERE bucket_key = ? AND intrabar_held_at_close IS NOT NULL",
                arguments: [bucket.storageKey]
            )
            let repaintRate: Double?
            if intrabarRows.isEmpty {
                repaintRate = nil
            } else {
                let repainted = intrabarRows.filter { ($0["intrabar_held_at_close"] as Int?) == 0 }.count
                repaintRate = Double(repainted) / Double(intrabarRows.count)
            }
            let muted = trailing.count >= 20 && tWins <= 7
            return SymbolBreakdownStats(
                bucket: bucket,
                totalNonTie: total,
                wins: wins,
                trailing20Wins: tWins,
                trailing20Count: trailing.count,
                repaintRate: repaintRate,
                isAutoMuted: muted
            )
        }
    }

    public func recomputePooledHolmBonferroniAndPromotions() throws {
        let selectedFilter = selectedSymbolsForHolm
        try pool.write { db in
            let allKeys: [String]
            if selectedFilter.isEmpty {
                allKeys = try String.fetchAll(db, sql: "SELECT DISTINCT pooled_key FROM shadow_signals WHERE outcome IN ('win', 'loss')")
            } else {
                let ordered = Array(selectedFilter)
                let placeholders = Array(repeating: "?", count: ordered.count).joined(separator: ",")
                let args = StatementArguments(ordered.map { $0 as (any DatabaseValueConvertible)? })
                allKeys = try String.fetchAll(
                    db,
                    sql: "SELECT DISTINCT pooled_key FROM shadow_signals WHERE outcome IN ('win', 'loss') AND symbol IN (\(placeholders))",
                    arguments: args
                )
            }

            var pValues: [PooledStrategyKey: Double] = [:]
            var countsByKey: [PooledStrategyKey: Int] = [:]

            for keyStr in allKeys {
                guard let parsed = Self.parsePooledKey(keyStr) else { continue }
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT outcome, payout_decimal FROM shadow_signals WHERE pooled_key = ? AND outcome IN ('win', 'loss')",
                    arguments: [keyStr]
                )
                let total = rows.count
                guard total > 0 else { continue }
                let wins = rows.filter { ($0["outcome"] as String?) == "win" }.count
                let avgPayout = rows.compactMap { $0["payout_decimal"] as Double? }.reduce(0, +) / Double(total)
                let pBE = StatisticalCalibration.breakEvenProbability(payoutDecimal: avgPayout)
                let pVal = StatisticalCalibration.exactOneSidedBinomialPValue(wins: wins, total: total, nullProb: pBE)
                pValues[parsed] = pVal
                countsByKey[parsed] = total
            }

            let m = pValues.count
            let holmMap = StatisticalCalibration.holmBonferroniAdjustedSignificance(pValuesByKey: pValues, alpha: 0.05)

            for (key, isSig) in holmMap {
                let total = countsByKey[key] ?? 0
                let existingRow = try Row.fetchOne(
                    db,
                    sql: "SELECT promotion_status, is_cooling_down FROM pooled_promotions WHERE pooled_key = ?",
                    arguments: [key.storageKey]
                )
                let statusStr: String = (existingRow?["promotion_status"] as String?) ?? "shadowOnly"
                let currentStatus = StrategyPromotionStatus(rawValue: statusStr) ?? .shadowOnly
                let coolingInt: Int = (existingRow?["is_cooling_down"] as Int?) ?? 0
                let isCooling = coolingInt == 1

                var nextStatus = currentStatus
                if currentStatus == .demoForwardTesting && total >= 200 && isSig && !isCooling {
                    nextStatus = .realEligible
                } else if currentStatus == .realEligible && (!isSig || isCooling) {
                    nextStatus = .demoForwardTesting
                }

                try db.execute(
                    sql: """
                    INSERT INTO pooled_promotions (pooled_key, promotion_status, holm_significant, total_buckets_m, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(pooled_key) DO UPDATE SET
                        promotion_status = excluded.promotion_status,
                        holm_significant = excluded.holm_significant,
                        total_buckets_m = excluded.total_buckets_m,
                        updated_at = excluded.updated_at
                    """,
                    arguments: [key.storageKey, nextStatus.rawValue, isSig ? 1 : 0, m, Date().timeIntervalSince1970]
                )
            }
        }
    }

    public func fetchAllSignals(since epoch: TimeInterval = 0) throws -> [ShadowSignalRecord] {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, symbol, direction, candle_open_time, target_expiry_time, entry_price, outcome, created_at FROM shadow_signals WHERE created_at >= ? ORDER BY created_at DESC",
                arguments: [epoch]
            )
            return rows.map { row in
                let dirRaw: String = row["direction"]
                return ShadowSignalRecord(
                    id: row["id"],
                    symbol: row["symbol"],
                    direction: TradeDirection(rawValue: dirRaw) ?? .call,
                    candleOpenTime: row["candle_open_time"],
                    targetExpiryTime: row["target_expiry_time"],
                    entryPrice: row["entry_price"],
                    outcome: row["outcome"],
                    createdAt: row["created_at"]
                )
            }
        }
    }

    public func fetchAllPooledKeys() throws -> [PooledStrategyKey] {
        try pool.read { db in
            let keys = try String.fetchAll(db, sql: "SELECT DISTINCT pooled_key FROM shadow_signals UNION SELECT pooled_key FROM pooled_promotions")
            return keys.compactMap(Self.parsePooledKey)
        }
    }

    private static func gradeDirection(_ dir: TradeDirection, entry: Double, close: Double) -> String {
        if abs(close - entry) < 1e-12 { return "tie" }
        let won = (dir == .call) ? (close > entry) : (close < entry)
        return won ? "win" : "loss"
    }

    private static func updateQuarantineStatus(db: Database, pooledKey: String) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT outcome, payout_decimal, was_quarantined_shadow, target_expiry_time
            FROM shadow_signals
            WHERE pooled_key = ? AND outcome IN ('win', 'loss')
            ORDER BY target_expiry_time ASC
            """,
            arguments: [pooledKey]
        )
        guard !rows.isEmpty else { return }

        let promoRow = try Row.fetchOne(
            db,
            sql: "SELECT is_cooling_down, quarantine_entered_at FROM pooled_promotions WHERE pooled_key = ?",
            arguments: [pooledKey]
        )
        let coolingVal: Int = (promoRow?["is_cooling_down"] as Int?) ?? 0
        var isCooling = coolingVal == 1
        var enteredAt: Double? = promoRow?["quarantine_entered_at"]

        let avgPayout = rows.compactMap { $0["payout_decimal"] as Double? }.reduce(0, +) / Double(rows.count)
        let pBE = StatisticalCalibration.breakEvenProbability(payoutDecimal: avgPayout)

        if isCooling {
            let recoveryRows = rows.filter {
                let wasQ: Int = ($0["was_quarantined_shadow"] as Int?) ?? 0
                let expT: Double = ($0["target_expiry_time"] as Double?) ?? 0
                return wasQ == 1 || expT >= (enteredAt ?? 0)
            }
            let recCount = recoveryRows.count
            let recWins = recoveryRows.filter { ($0["outcome"] as String?) == "win" }.count
            if recCount >= 15 && (Double(recWins) / Double(recCount)) > (pBE + 0.05) {
                isCooling = false
                enteredAt = nil
            }
        } else {
            let trailing20 = rows.suffix(20)
            let t20Wins = trailing20.filter { ($0["outcome"] as String?) == "win" }.count
            var consecLosses = 0
            for r in rows.reversed() {
                if (r["outcome"] as String?) == "loss" {
                    consecLosses += 1
                } else {
                    break
                }
            }
            if (trailing20.count >= 20 && t20Wins <= 7) || consecLosses >= 4 {
                isCooling = true
                enteredAt = (rows.last?["target_expiry_time"] as Double?) ?? Date().timeIntervalSince1970
            }
        }

        try db.execute(
            sql: """
            INSERT INTO pooled_promotions (pooled_key, promotion_status, is_cooling_down, quarantine_entered_at, updated_at)
            VALUES (?, 'shadowOnly', ?, ?, ?)
            ON CONFLICT(pooled_key) DO UPDATE SET
                is_cooling_down = excluded.is_cooling_down,
                quarantine_entered_at = excluded.quarantine_entered_at,
                updated_at = excluded.updated_at
            """,
            arguments: [pooledKey, isCooling ? 1 : 0, enteredAt, Date().timeIntervalSince1970]
        )
    }

    private static func computePooledStats(db: Database, key: PooledStrategyKey) throws -> PooledCalibrationStats {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT outcome, payout_decimal, was_quarantined_shadow, target_expiry_time
            FROM shadow_signals
            WHERE pooled_key = ? AND outcome IN ('win', 'loss')
            ORDER BY target_expiry_time ASC
            """,
            arguments: [key.storageKey]
        )

        let total = rows.count
        let wins = rows.filter { ($0["outcome"] as String?) == "win" }.count
        let trailing = rows.suffix(20)
        let t20Wins = trailing.filter { ($0["outcome"] as String?) == "win" }.count

        var consecLosses = 0
        for r in rows.reversed() {
            if (r["outcome"] as String?) == "loss" { consecLosses += 1 } else { break }
        }

        let promoRow = try Row.fetchOne(
            db,
            sql: "SELECT promotion_status, is_cooling_down, quarantine_entered_at, holm_significant, total_buckets_m FROM pooled_promotions WHERE pooled_key = ?",
            arguments: [key.storageKey]
        )
        let statusStr: String = (promoRow?["promotion_status"] as String?) ?? "shadowOnly"
        let status = StrategyPromotionStatus(rawValue: statusStr) ?? .shadowOnly
        let coolingVal: Int = (promoRow?["is_cooling_down"] as Int?) ?? 0
        let isCooling = coolingVal == 1
        let enteredAt: Double? = promoRow?["quarantine_entered_at"]
        let holmInt: Int = (promoRow?["holm_significant"] as Int?) ?? 0
        let holmSig = holmInt == 1
        let m: Int = (promoRow?["total_buckets_m"] as Int?) ?? 0

        let recoveryRows = isCooling
            ? rows.filter {
                let wasQ: Int = ($0["was_quarantined_shadow"] as Int?) ?? 0
                let expT: Double = ($0["target_expiry_time"] as Double?) ?? 0
                return wasQ == 1 || expT > (enteredAt ?? Double.greatestFiniteMagnitude)
            }
            : []
        let recCount = recoveryRows.count
        let recWR: Double? = recCount > 0 ? Double(recoveryRows.filter { ($0["outcome"] as String?) == "win" }.count) / Double(recCount) : nil

        let avgPayout = total > 0 ? rows.compactMap { $0["payout_decimal"] as Double? }.reduce(0, +) / Double(total) : 0.82
        let pBE = StatisticalCalibration.breakEvenProbability(payoutDecimal: avgPayout)
        let (wLow, wHigh) = StatisticalCalibration.wilson95Interval(wins: wins, total: total)
        let pVal = StatisticalCalibration.exactOneSidedBinomialPValue(wins: wins, total: total, nullProb: pBE)

        let intrabarRows = try Row.fetchAll(
            db,
            sql: "SELECT intrabar_held_at_close FROM shadow_signals WHERE pooled_key = ? AND intrabar_held_at_close IS NOT NULL",
            arguments: [key.storageKey]
        )
        let repaintRate: Double? = intrabarRows.isEmpty
            ? nil
            : Double(intrabarRows.filter { ($0["intrabar_held_at_close"] as Int?) == 0 }.count) / Double(intrabarRows.count)

        return PooledCalibrationStats(
            pooledKey: key,
            totalNonTie: total,
            wins: wins,
            trailing20Wins: t20Wins,
            trailing20Count: trailing.count,
            consecutiveLosses: consecLosses,
            isCoolingDownQuarantine: isCooling,
            shadowRecoveryCount: recCount,
            shadowRecoveryWinRate: recWR,
            wilsonLower95: wLow,
            wilsonUpper95: wHigh,
            rawBinomialPValue: pVal,
            holmAdjustedSignificant: holmSig,
            totalBucketsTestedM: m,
            repaintRate: repaintRate,
            promotionStatus: status,
            isAutoMuted: isCooling
        )
    }

    private static func parsePooledKey(_ str: String) -> PooledStrategyKey? {
        let parts = str.split(separator: "|").map(String.init)
        guard parts.count == 4,
              let strat = StrategyID(rawValue: parts[0]),
              let mk = MarketKind(rawValue: parts[1]),
              let expInt = Int(parts[2]),
              let exp = ExpiryHorizon(rawValue: expInt),
              let em = EntryMode(rawValue: parts[3]) else { return nil }
        return PooledStrategyKey(strategyID: strat, marketKind: mk, expiryHorizon: exp, entryMode: em)
    }
}

import Foundation
import GRDB

public struct PassiveFillRecord: Sendable, Equatable, Identifiable {
    public var id: String { orderID }
    public let orderID: String
    public let symbol: String
    public let direction: TradeDirection
    public let stake: Double
    public let openTime: TimeInterval
    public let expiryTime: TimeInterval
    public let profit: Double?
    public let isWin: Bool?
}

/// Phantom-typed isolated ledger store (`LedgerStore<RealMode>` vs `LedgerStore<DemoMode>`).
/// Physically separated into `ledger_real.sqlite` (`CHECK (is_demo = 0)`) and `ledger_demo.sqlite` (`CHECK (is_demo = 1)`).
public actor LedgerStore<Mode: LedgerMode>: LedgerStoring {
    private let pool: DatabasePool

    public init(pool: DatabasePool) {
        self.pool = pool
    }

    public func recordPassiveFill(
        orderID: String,
        symbol: String,
        direction: TradeDirection,
        stake: Double,
        openTime: TimeInterval,
        expiryTime: TimeInterval
    ) throws {
        try pool.write { db in
            try db.execute(
                sql: """
                INSERT OR IGNORE INTO passive_fills (order_id, is_demo, symbol, direction, stake, open_time, expiry_time)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [orderID, Mode.isDemoFlag, symbol, direction.rawValue, stake, openTime, expiryTime]
            )
        }
    }

    public func settlePassiveFill(orderID: String, profit: Double, isWin: Bool) throws {
        let utcDay = Self.utcDayString(for: Date())
        try pool.write { db in
            let stake = (try Double.fetchOne(db, sql: "SELECT stake FROM passive_fills WHERE order_id = ?", arguments: [orderID])) ?? 0.0
            try db.execute(
                sql: "UPDATE passive_fills SET profit = ?, is_win = ?, settled_at = ? WHERE order_id = ?",
                arguments: [profit, isWin ? 1 : 0, Date().timeIntervalSince1970, orderID]
            )

            if let row = try Row.fetchOne(db, sql: "SELECT * FROM daily_equity WHERE utc_day = ?", arguments: [utcDay]) {
                let curr: Double = row["current_equity"]
                let peak: Double = row["peak_equity"]
                let trades: Int = row["trades_today"]
                let consec: Int = row["consecutive_losses"]
                let newCurr = curr + profit
                let newPeak = max(peak, newCurr)
                let newConsec = isWin ? 0 : (consec + 1)
                let lastLossStake: Double? = isWin ? nil : stake

                try db.execute(
                    sql: """
                    UPDATE daily_equity
                    SET current_equity = ?, peak_equity = ?, trades_today = ?, consecutive_losses = ?, last_loss_stake = ?
                    WHERE utc_day = ?
                    """,
                    arguments: [newCurr, newPeak, trades + 1, newConsec, lastLossStake, utcDay]
                )
            } else {
                let startEq = 1000.0
                let newCurr = startEq + profit
                try db.execute(
                    sql: """
                    INSERT INTO daily_equity (utc_day, is_demo, starting_equity, current_equity, peak_equity, trades_today, consecutive_losses, last_loss_stake)
                    VALUES (?, ?, ?, ?, ?, 1, ?, ?)
                    """,
                    arguments: [utcDay, Mode.isDemoFlag, startEq, newCurr, max(startEq, newCurr), isWin ? 0 : 1, isWin ? nil : stake]
                )
            }
        }
    }

    public func syncStartingEquityIfNeeded(_ equity: Double, for utcDayOverride: String? = nil) throws {
        guard equity > 0 else { return }
        let utcDay = utcDayOverride ?? Self.utcDayString(for: Date())
        try pool.write { db in
            try db.execute(
                sql: """
                INSERT OR IGNORE INTO daily_equity (utc_day, is_demo, starting_equity, current_equity, peak_equity, trades_today, consecutive_losses)
                VALUES (?, ?, ?, ?, ?, 0, 0)
                """,
                arguments: [utcDay, Mode.isDemoFlag, equity, equity, equity]
            )
        }
    }

    public func loadDailyEquitySummary(for utcDay: String) throws -> (
        startingEquity: Double,
        currentEquity: Double,
        peakEquity: Double,
        tradesToday: Int,
        consecutiveLosses: Int,
        lastLossStake: Double?
    ) {
        try pool.read { db in
            if let row = try Row.fetchOne(db, sql: "SELECT * FROM daily_equity WHERE utc_day = ?", arguments: [utcDay]) {
                return (
                    row["starting_equity"],
                    row["current_equity"],
                    row["peak_equity"],
                    row["trades_today"],
                    row["consecutive_losses"],
                    row["last_loss_stake"]
                )
            }
            return (1000.0, 1000.0, 1000.0, 0, 0, nil)
        }
    }

    public func saveLockoutAnchor(_ anchor: LockoutAnchor?) throws {
        let jsonStr: String?
        if let anchor {
            let data = try JSONEncoder().encode(anchor)
            jsonStr = String(data: data, encoding: .utf8)
        } else {
            jsonStr = nil
        }
        try pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO lockout_state (id, is_demo, anchor_json) VALUES (1, ?, ?)
                ON CONFLICT(id) DO UPDATE SET anchor_json = excluded.anchor_json
                """,
                arguments: [Mode.isDemoFlag, jsonStr]
            )
        }
    }

    public func loadLockoutAnchor() throws -> LockoutAnchor? {
        try pool.read { db in
            guard let str = try String.fetchOne(db, sql: "SELECT anchor_json FROM lockout_state WHERE id = 1"),
                  let data = str.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(LockoutAnchor.self, from: data)
        }
    }

    public func fetchSettledFills(limit: Int = 500) throws -> [PassiveFillRecord] {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM passive_fills WHERE profit IS NOT NULL ORDER BY open_time DESC LIMIT ?",
                arguments: [limit]
            )
            return rows.map { row in
                PassiveFillRecord(
                    orderID: row["order_id"],
                    symbol: row["symbol"],
                    direction: TradeDirection(rawValue: row["direction"]) ?? .call,
                    stake: row["stake"],
                    openTime: row["open_time"],
                    expiryTime: row["expiry_time"],
                    profit: row["profit"],
                    isWin: (row["is_win"] as Int?).map { $0 == 1 }
                )
            }
        }
    }

    public func recordExecutionTelemetry(orderID: String, symbol: String, direction: TradeDirection, tapLagMs: Double, entrySlippage: Double) throws {
        try pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO execution_telemetry (is_demo, order_id, symbol, direction, tap_lag_ms, entry_slippage, recorded_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [Mode.isDemoFlag, orderID, symbol, direction.rawValue, tapLagMs, entrySlippage, Date().timeIntervalSince1970]
            )
        }
    }

    public func recentTapLagsMs(limit: Int = 50) throws -> [Double] {
        try pool.read { db in
            try Double.fetchAll(db, sql: "SELECT tap_lag_ms FROM execution_telemetry ORDER BY recorded_at DESC LIMIT ?", arguments: [limit])
        }
    }

    public static func utcDayString(for date: Date) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }
}

extension LedgerStore where Mode == DemoMode {
    /// Isolated Demo sandbox reset: touches ONLY `ledger_demo.sqlite`. Never touches `ledger_real.sqlite` or `shadow_signals.sqlite`.
    public func resetDemoSandbox() throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM passive_fills")
            try db.execute(sql: "DELETE FROM daily_equity")
            try db.execute(sql: "DELETE FROM lockout_state")
            try db.execute(sql: "DELETE FROM execution_telemetry")
        }
    }
}

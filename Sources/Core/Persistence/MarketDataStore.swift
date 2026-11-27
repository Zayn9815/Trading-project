import Foundation
import GRDB

/// Persists closed candles, scan selection, app metadata (`ProtocolConfig`, disclosure acceptance,
/// signing refresh timestamp), and runs launch-time retention pruning (1m 60d, 5m 90d, 30m/1h 365d).
public actor MarketDataStore {
    private let pool: DatabasePool

    public init(pool: DatabasePool) {
        self.pool = pool
    }

    public func upsertCandles(_ candles: [ClosedCandle]) throws {
        guard !candles.isEmpty else { return }
        try pool.write { db in
            for c in candles {
                try db.execute(
                    sql: """
                    INSERT INTO candles (
                        symbol, timeframe_sec, open_time, open, high, low, close,
                        payout_pct, payout_source, price_t0, price_t05, price_t10, price_t20, second_55_price
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(symbol, timeframe_sec, open_time) DO UPDATE SET
                        open = excluded.open,
                        high = excluded.high,
                        low = excluded.low,
                        close = excluded.close,
                        payout_pct = COALESCE(excluded.payout_pct, candles.payout_pct),
                        payout_source = CASE WHEN excluded.payout_source = 'liveCaptured' THEN 'liveCaptured' ELSE candles.payout_source END,
                        price_t0 = COALESCE(excluded.price_t0, candles.price_t0),
                        price_t05 = COALESCE(excluded.price_t05, candles.price_t05),
                        price_t10 = COALESCE(excluded.price_t10, candles.price_t10),
                        price_t20 = COALESCE(excluded.price_t20, candles.price_t20),
                        second_55_price = COALESCE(excluded.second_55_price, candles.second_55_price)
                    """,
                    arguments: [
                        c.symbol, c.timeframe.rawValue, c.openTime, c.open, c.high, c.low, c.close,
                        c.payoutPct, c.payoutSource.rawValue, c.priceAtT0, c.priceAtT05, c.priceAtT10, c.priceAtT20, c.second55Price
                    ]
                )
            }
        }
    }

    public func fetchCandles(symbol: String, timeframe: Timeframe, limit: Int = 500) throws -> [ClosedCandle] {
        try pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT * FROM (
                    SELECT * FROM candles
                    WHERE symbol = ? AND timeframe_sec = ?
                    ORDER BY open_time DESC
                    LIMIT ?
                ) ORDER BY open_time ASC
                """,
                arguments: [symbol, timeframe.rawValue, limit]
            )
            return rows.map { Self.rowToCandle($0) }
        }
    }

    public func pruneExpiredCandles(nowEpoch: TimeInterval = Date().timeIntervalSince1970) throws {
        let m1Cutoff = nowEpoch - (60.0 * 86_400.0)
        let m5Cutoff = nowEpoch - (90.0 * 86_400.0)
        let htfCutoff = nowEpoch - (365.0 * 86_400.0)

        try pool.write { db in
            try db.execute(sql: "DELETE FROM candles WHERE timeframe_sec = ? AND open_time < ?", arguments: [Timeframe.m1.rawValue, m1Cutoff])
            try db.execute(sql: "DELETE FROM candles WHERE timeframe_sec = ? AND open_time < ?", arguments: [Timeframe.m5.rawValue, m5Cutoff])
            try db.execute(sql: "DELETE FROM candles WHERE timeframe_sec IN (?, ?) AND open_time < ?", arguments: [Timeframe.m30.rawValue, Timeframe.h1.rawValue, htfCutoff])
        }
    }

    // MARK: - Scan Selection Persistence
    public func saveSelectedPairs(_ pairs: [SelectedPairConfig]) throws {
        let encoder = JSONEncoder()
        try pool.write { db in
            try db.execute(sql: "DELETE FROM scan_selection")
            for pair in pairs {
                let tfJSON = String(data: try encoder.encode(Array(pair.enabledTimeframes)), encoding: .utf8) ?? "[]"
                let modeJSON = String(data: try encoder.encode(pair.entryModeByTimeframe), encoding: .utf8) ?? "{}"
                try db.execute(
                    sql: """
                    INSERT INTO scan_selection (symbol, display_name, market_kind, sort_order, enabled_timeframes_json, entry_modes_json)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [pair.symbol, pair.displayName, pair.marketKind.rawValue, pair.sortOrder, tfJSON, modeJSON]
                )
            }
        }
    }

    public func loadSelectedPairs() throws -> [SelectedPairConfig] {
        let decoder = JSONDecoder()
        return try pool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM scan_selection ORDER BY sort_order ASC")
            return rows.compactMap { row -> SelectedPairConfig? in
                guard let sym: String = row["symbol"],
                      let name: String = row["display_name"],
                      let mkRaw: String = row["market_kind"],
                      let mk = MarketKind(rawValue: mkRaw),
                      let order: Int = row["sort_order"],
                      let tfStr: String = row["enabled_timeframes_json"],
                      let modeStr: String = row["entry_modes_json"] else { return nil }
                let tfs = (try? decoder.decode([Timeframe].self, from: Data(tfStr.utf8))) ?? [.m1, .m5]
                let modes = (try? decoder.decode([Timeframe: EntryMode].self, from: Data(modeStr.utf8))) ?? [:]
                return SelectedPairConfig(
                    symbol: sym,
                    displayName: name,
                    marketKind: mk,
                    sortOrder: order,
                    enabledTimeframes: Set(tfs),
                    entryModeByTimeframe: modes
                )
            }
        }
    }

    // MARK: - App Meta Persistence (GRDB-backed, immune to UserDefaults loss)
    public func setMeta(key: String, value: String) throws {
        try pool.write { db in
            try db.execute(
                sql: "INSERT INTO app_meta (key, value, updated_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
                arguments: [key, value, Date().timeIntervalSince1970]
            )
        }
    }

    public func getMeta(key: String) throws -> String? {
        try pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM app_meta WHERE key = ?", arguments: [key])
        }
    }

    public func saveProtocolConfig(_ config: ProtocolConfig) throws {
        let data = try JSONEncoder().encode(config)
        if let str = String(data: data, encoding: .utf8) {
            try setMeta(key: "protocol_config", value: str)
        }
    }

    public func loadProtocolConfig() throws -> ProtocolConfig {
        guard let str = try getMeta(key: "protocol_config"),
              let cfg = try? JSONDecoder().decode(ProtocolConfig.self, from: Data(str.utf8)) else {
            return ProtocolConfig()
        }
        return cfg
    }

    public func hasAcceptedDisclosure() throws -> Bool {
        (try getMeta(key: "disclosure_accepted_v1")) == "true"
    }

    public func markDisclosureAccepted() throws {
        try setMeta(key: "disclosure_accepted_v1", value: "true")
    }

    public static func rowToCandle(_ row: Row) -> ClosedCandle {
        ClosedCandle(
            symbol: row["symbol"],
            timeframe: Timeframe(rawValue: row["timeframe_sec"]) ?? .m1,
            openTime: row["open_time"],
            open: row["open"],
            high: row["high"],
            low: row["low"],
            close: row["close"],
            payoutPct: row["payout_pct"],
            payoutSource: PayoutSource(rawValue: row["payout_source"] ?? "syntheticFallback") ?? .syntheticFallback,
            priceAtT0: row["price_t0"],
            priceAtT05: row["price_t05"],
            priceAtT10: row["price_t10"],
            priceAtT20: row["price_t20"],
            second55Price: row["second_55_price"]
        )
    }
}

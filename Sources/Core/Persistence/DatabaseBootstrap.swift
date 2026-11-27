import Foundation
import GRDB

/// Manages the 4 physically isolated GRDB 7 WAL SQLite pools in `Library/Application Support/Database/`:
/// 1. `market_candles.sqlite` — candles, scan_selection, app_meta (disclosure, protocol config, signing date)
/// 2. `shadow_signals.sqlite` — account-agnostic shadow signals (NO `is_demo` column), promotions, quarantine
/// 3. `ledger_real.sqlite` — Real passive fills (`CHECK (is_demo = 0)`), equity, RiskGuard, lockout anchor, execution_telemetry
/// 4. `ledger_demo.sqlite` — Demo passive fills (`CHECK (is_demo = 1)`), equity, RiskGuard, lockout anchor, execution_telemetry
public final class DatabaseBootstrap: Sendable {
    public let marketPool: DatabasePool
    public let shadowPool: DatabasePool
    public let realLedgerPool: DatabasePool
    public let demoLedgerPool: DatabasePool
    public let baseDirectory: URL

    public init(baseDirectory: URL? = nil) throws {
        let dir: URL
        if let baseDirectory {
            dir = baseDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } else {
            dir = try RuntimeContainerPaths.databaseDirectory()
        }
        self.baseDirectory = dir

        self.marketPool = try Self.openPool(at: dir.appendingPathComponent("market_candles.sqlite"))
        self.shadowPool = try Self.openPool(at: dir.appendingPathComponent("shadow_signals.sqlite"))
        self.realLedgerPool = try Self.openPool(at: dir.appendingPathComponent(RealMode.databaseFilename))
        self.demoLedgerPool = try Self.openPool(at: dir.appendingPathComponent(DemoMode.databaseFilename))

        try Self.migrateMarketDB(marketPool)
        try Self.migrateShadowDB(shadowPool)
        try Self.migrateLedgerDB(realLedgerPool, expectedIsDemo: RealMode.isDemoFlag)
        try Self.migrateLedgerDB(demoLedgerPool, expectedIsDemo: DemoMode.isDemoFlag)
    }

    private static func openPool(at url: URL) throws -> DatabasePool {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL;")
            try db.execute(sql: "PRAGMA synchronous = NORMAL;")
            try db.execute(sql: "PRAGMA foreign_keys = ON;")
        }
        return try DatabasePool(path: url.path, configuration: config)
    }

    private static func migrateMarketDB(_ pool: DatabasePool) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_market_schema") { db in
            try db.create(table: "candles", ifNotExists: true) { t in
                t.column("symbol", .text).notNull()
                t.column("timeframe_sec", .integer).notNull()
                t.column("open_time", .double).notNull()
                t.column("open", .double).notNull()
                t.column("high", .double).notNull()
                t.column("low", .double).notNull()
                t.column("close", .double).notNull()
                t.column("payout_pct", .double)
                t.column("payout_source", .text).notNull()
                t.column("price_t0", .double)
                t.column("price_t05", .double)
                t.column("price_t10", .double)
                t.column("price_t20", .double)
                t.column("second_55_price", .double)
                t.primaryKey(["symbol", "timeframe_sec", "open_time"])
            }
            try db.create(index: "idx_candles_sym_tf_time", on: "candles", columns: ["symbol", "timeframe_sec", "open_time"], ifNotExists: true)

            try db.create(table: "scan_selection", ifNotExists: true) { t in
                t.column("symbol", .text).primaryKey()
                t.column("display_name", .text).notNull()
                t.column("market_kind", .text).notNull()
                t.column("sort_order", .integer).notNull()
                t.column("enabled_timeframes_json", .text).notNull()
                t.column("entry_modes_json", .text).notNull()
            }

            try db.create(table: "app_meta", ifNotExists: true) { t in
                t.column("key", .text).primaryKey()
                t.column("value", .text).notNull()
                t.column("updated_at", .double).notNull()
            }
        }
        try migrator.migrate(pool)
    }

    private static func migrateShadowDB(_ pool: DatabasePool) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_shadow_schema") { db in
            // Strictly account-agnostic: NO `is_demo` column exists in shadow_signals.sqlite
            try db.create(table: "shadow_signals", ifNotExists: true) { t in
                t.column("id", .text).primaryKey()
                t.column("pooled_key", .text).notNull()
                t.column("bucket_key", .text).notNull()
                t.column("symbol", .text).notNull()
                t.column("market_kind", .text).notNull()
                t.column("signal_tf_sec", .integer).notNull()
                t.column("expiry_horizon_sec", .integer).notNull()
                t.column("strategy_id", .text).notNull()
                t.column("entry_mode", .text).notNull()
                t.column("direction", .text).notNull()
                t.column("candle_open_time", .double).notNull()
                t.column("target_expiry_time", .double).notNull()
                t.column("entry_price", .double).notNull()
                t.column("price_lag_1s", .double)
                t.column("close_price", .double)
                t.column("payout_decimal", .double).notNull()
                t.column("outcome", .text) // "win", "loss", "tie", or NULL pending
                t.column("outcome_lag_1s", .text)
                t.column("intrabar_held_at_close", .integer) // 1 = held, 0 = repainted
                t.column("was_quarantined_shadow", .integer).notNull().defaults(to: 0)
                t.column("created_at", .double).notNull()
            }
            try db.create(index: "idx_shadow_pooled", on: "shadow_signals", columns: ["pooled_key", "target_expiry_time"], ifNotExists: true)
            try db.create(index: "idx_shadow_expiry", on: "shadow_signals", columns: ["symbol", "target_expiry_time"], ifNotExists: true)

            try db.create(table: "pooled_promotions", ifNotExists: true) { t in
                t.column("pooled_key", .text).primaryKey()
                t.column("promotion_status", .text).notNull()
                t.column("lab_oos_win_rate", .double)
                t.column("lab_oos_trades", .integer).notNull().defaults(to: 0)
                t.column("is_cooling_down", .integer).notNull().defaults(to: 0)
                t.column("quarantine_entered_at", .double)
                t.column("holm_significant", .integer).notNull().defaults(to: 0)
                t.column("total_buckets_m", .integer).notNull().defaults(to: 0)
                t.column("updated_at", .double).notNull()
            }
        }
        try migrator.migrate(pool)
    }

    private static func migrateLedgerDB(_ pool: DatabasePool, expectedIsDemo: Int) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_ledger_schema") { db in
            // Enforce physical Demo vs Real isolation at the SQLite CHECK constraint level
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS passive_fills (
                    order_id TEXT PRIMARY KEY NOT NULL,
                    is_demo INTEGER NOT NULL CHECK (is_demo = \(expectedIsDemo)),
                    symbol TEXT NOT NULL,
                    direction TEXT NOT NULL,
                    stake REAL NOT NULL,
                    open_time REAL NOT NULL,
                    expiry_time REAL NOT NULL,
                    profit REAL,
                    is_win INTEGER,
                    settled_at REAL
                );
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS daily_equity (
                    utc_day TEXT PRIMARY KEY NOT NULL,
                    is_demo INTEGER NOT NULL CHECK (is_demo = \(expectedIsDemo)),
                    starting_equity REAL NOT NULL,
                    current_equity REAL NOT NULL,
                    peak_equity REAL NOT NULL,
                    trades_today INTEGER NOT NULL DEFAULT 0,
                    consecutive_losses INTEGER NOT NULL DEFAULT 0,
                    last_loss_stake REAL
                );
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS lockout_state (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    is_demo INTEGER NOT NULL CHECK (is_demo = \(expectedIsDemo)),
                    anchor_json TEXT
                );
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS execution_telemetry (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    is_demo INTEGER NOT NULL CHECK (is_demo = \(expectedIsDemo)),
                    order_id TEXT NOT NULL,
                    symbol TEXT NOT NULL,
                    direction TEXT NOT NULL,
                    tap_lag_ms REAL NOT NULL,
                    entry_slippage REAL NOT NULL,
                    recorded_at REAL NOT NULL
                );
            """)
        }
        try migrator.migrate(pool)
    }
}

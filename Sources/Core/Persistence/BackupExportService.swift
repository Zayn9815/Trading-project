import Foundation
import GRDB

/// Performs WAL-safe SQLite backups and Strategy Lab CSV exports into `Documents/Backups/<ISO8601>/`.
/// Never opens live WAL SQLite databases directly over external/SMB volumes.
public actor BackupExportService {
    private let bootstrap: DatabaseBootstrap

    public init(bootstrap: DatabaseBootstrap) {
        self.bootstrap = bootstrap
    }

    public func exportFullBackupNow() throws -> URL {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let stamp = iso.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folder = try RuntimeContainerPaths.backupsDirectory().appendingPathComponent(stamp, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try backupPool(bootstrap.marketPool, to: folder.appendingPathComponent("market_candles.sqlite"))
        try backupPool(bootstrap.shadowPool, to: folder.appendingPathComponent("shadow_signals.sqlite"))
        try backupPool(bootstrap.realLedgerPool, to: folder.appendingPathComponent("ledger_real.sqlite"))
        try backupPool(bootstrap.demoLedgerPool, to: folder.appendingPathComponent("ledger_demo.sqlite"))

        let manifest: [String: String] = [
            "app": "Kryos Signal",
            "bundleID": "com.kryossignal.quant.ios",
            "exportedAt": ISO8601DateFormatter().string(from: Date())
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try data.write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
        return folder
    }

    public func exportWalkForwardCSV(_ report: WalkForwardReport) throws -> URL {
        let folder = try RuntimeContainerPaths.backupsDirectory()
        let filename = "StrategyLab_\(report.pooledKey.strategyID.rawValue)_\(Int(Date().timeIntervalSince1970)).csv"
        let fileURL = folder.appendingPathComponent(filename)

        var lines: [String] = [
            "metric,value",
            "strategy,\(report.pooledKey.strategyID.rawValue)",
            "market_kind,\(report.pooledKey.marketKind.rawValue)",
            "effective_expiry_sec,\(report.effectiveExpiryHorizon.rawValue)",
            "entry_mode,\(report.pooledKey.entryMode.rawValue)",
            "oos_trades,\(report.oosTradeCount)",
            "oos_win_rate,\(String(format: "%.4f", report.oosWinRate))",
            "wilson_lower_95,\(String(format: "%.4f", report.wilsonLower95))",
            "bootstrap_p50_mdd,\(String(format: "%.4f", report.bootstrapP50MDD))",
            "bootstrap_p95_mdd,\(String(format: "%.4f", report.bootstrapP95MDD))",
            "bootstrap_p99_mdd,\(String(format: "%.4f", report.bootstrapP99MDD))",
            "bootstrap_p99_loss_streak,\(report.bootstrapP99LossStreak)",
            "prob_dd_20pct,\(String(format: "%.4f", report.probabilityDD20Pct))",
            "passes_demo_gate,\(report.passesDemoPromotionGate)"
        ]
        for (lag, ev) in report.evByTapLag.sorted(by: { $0.key < $1.key }) {
            lines.append("ev_lag_\(lag)s,\(String(format: "%.5f", ev))")
        }
        try lines.joined(separator: "\n").write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    private func backupPool(_ source: DatabasePool, to destinationURL: URL) throws {
        let destQueue = try DatabaseQueue(path: destinationURL.path)
        try source.backup(to: destQueue)
    }
}

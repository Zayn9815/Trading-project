import Foundation

/// Resolves LiveContainer-safe persistent storage directories.
/// - `Library/Application Support/Database/` holds all 4 GRDB 7 WAL pools (immune to cache purge).
/// - `Documents/Backups/` holds WAL-safe JSON/SQLite backups and Strategy Lab CSV exports.
/// - `Library/Caches/` holds disposable caches only (e.g., ForexFactory weekly JSON).
public enum RuntimeContainerPaths: Sendable {
    public static func applicationSupportDirectory() throws -> URL {
        let fm = FileManager.default
        let base = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base
    }

    public static func databaseDirectory() throws -> URL {
        let fm = FileManager.default
        let dir = try applicationSupportDirectory().appendingPathComponent("Database", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = false
        var mutableDir = dir
        try? mutableDir.setResourceValues(resourceValues)
        return dir
    }

    public static func databaseURL(filename: String) throws -> URL {
        try databaseDirectory().appendingPathComponent(filename, isDirectory: false)
    }

    public static func documentsDirectory() throws -> URL {
        let fm = FileManager.default
        return try fm.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
    }

    public static func backupsDirectory() throws -> URL {
        let fm = FileManager.default
        let dir = try documentsDirectory().appendingPathComponent("Backups", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    public static func cachesDirectory() throws -> URL {
        let fm = FileManager.default
        return try fm.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
    }
}

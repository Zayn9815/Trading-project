import Foundation
import UserNotifications

/// 7-day SideStore / LiveContainer signing-expiry countdown & Day 5 / Day 6 local notifications.
/// Persists last refresh timestamp inside `market_candles.sqlite` (`app_meta`).
public actor SigningReminderScheduler {
    private static let metaKey = "signing_last_refreshed_epoch"
    private let marketStore: MarketDataStore

    public init(marketStore: MarketDataStore) {
        self.marketStore = marketStore
    }

    public func lastRefreshDate() async -> Date {
        if let raw = try? await marketStore.getMeta(key: Self.metaKey),
           let epoch = Double(raw), epoch > 0 {
            return Date(timeIntervalSince1970: epoch)
        }
        let now = Date()
        try? await marketStore.setMeta(key: Self.metaKey, value: String(now.timeIntervalSince1970))
        return now
    }

    public func daysRemaining(now: Date = Date()) async -> Double {
        let last = await lastRefreshDate()
        let elapsed = max(0.0, now.timeIntervalSince(last))
        return max(0.0, 7.0 - (elapsed / 86_400.0))
    }

    public func markRefreshedToday(now: Date = Date()) async {
        try? await marketStore.setMeta(key: Self.metaKey, value: String(now.timeIntervalSince1970))
        await scheduleReminders(from: now)
    }

    public func scheduleReminders(from refreshDate: Date) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["kryos_sign_day5", "kryos_sign_day6"])

        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        guard granted else { return }

        let schedule: [(id: String, daysOffset: Double, title: String, body: String)] = [
            ("kryos_sign_day5", 5.0, "Kryos Signal Signing: 48h Left", "Refresh Kryos Signal in SideStore / LiveContainer within 48 hours to preserve your workspace."),
            ("kryos_sign_day6", 6.0, "Kryos Signal Signing: 24h Left", "Final 24h reminder: refresh Kryos Signal in SideStore / LiveContainer today.")
        ]

        for item in schedule {
            let fireDate = refreshDate.addingTimeInterval(item.daysOffset * 86_400.0)
            let delay = fireDate.timeIntervalSinceNow
            guard delay > 60 else { continue }

            let content = UNMutableNotificationContent()
            content.title = item.title
            content.body = item.body
            content.sound = .default

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            let req = UNNotificationRequest(identifier: item.id, content: content, trigger: trigger)
            try? await center.add(req)
        }
    }
}

import Foundation

public struct NewsBlackoutEvent: Sendable, Codable, Equatable {
    public let title: String
    public let currency: String
    public let impact: String
    public let timestamp: TimeInterval
}

public struct ReferenceQuote: Sendable, Equatable {
    public let symbol: String
    public let midPrice: Double
    public let monotonicArrivalSec: Double
}

/// External reference feeds client:
/// - Deriv Public WS (`frxEURUSD`, `frxXAUUSD`, etc.) for non-streamed Live Watchlist pairs & anomaly guard (never OTC)
/// - Optional OANDA v20 Practice stream
/// - Binance Public Crypto streams (`btcusdt@bookTicker`, NEVER PAXG/XAUT)
/// - ForexFactory weekly JSON cached 1h in `Library/Caches/` for +/-15 min High-Impact news blackout
public actor ExternalFeedsClient {
    private var referenceQuotes: [String: ReferenceQuote] = [:]
    private var cachedNews: [NewsBlackoutEvent] = []
    private var lastNewsFetchTime: TimeInterval = 0
    private var derivRequestTimestamps: [Double] = []
    private let maxDerivRequestsPerMinute = 220
    private var derivSocketTask: URLSessionWebSocketTask?
    private var binanceSocketTask: URLSessionWebSocketTask?
    private var subscribedDerivSymbols: Set<String> = []
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Symbol Mapping
    public static func derivSymbol(for quotexSymbol: String) -> String? {
        let lower = quotexSymbol.lowercased()
        if lower.contains("otc") { return nil }
        let cleaned = quotexSymbol
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "_", with: "")
            .uppercased()
        if cleaned.count == 6 {
            return "frx\(cleaned)"
        }
        return nil
    }

    public static func binanceStream(for quotexSymbol: String) -> String? {
        let cleaned = quotexSymbol.replacingOccurrences(of: "/", with: "").uppercased()
        if cleaned.contains("PAXG") || cleaned.contains("XAUT") || cleaned.contains("OTC") {
            return nil
        }
        if cleaned.hasPrefix("BTC") { return "btcusdt@bookTicker" }
        if cleaned.hasPrefix("ETH") { return "ethusdt@bookTicker" }
        return nil
    }

    // MARK: - Reference Quote & Anomaly Check
    public func updateReferenceQuote(symbol: String, midPrice: Double, monotonicSec: Double = ServerClockSync.currentMonotonicSeconds()) {
        guard midPrice.isFinite, midPrice > 0 else { return }
        referenceQuotes[symbol] = ReferenceQuote(symbol: symbol, midPrice: midPrice, monotonicArrivalSec: monotonicSec)
    }

    /// Returns `true` if the Quotex Live price agrees with the external reference mid-price
    /// within `1.5 * atr1m` and the reference quote is fresher than `3.0s`.
    public func isLivePriceWithinReferenceGuard(
        symbol: String,
        quotexPrice: Double,
        atr1m: Double,
        nowMonotonicSec: Double = ServerClockSync.currentMonotonicSeconds()
    ) -> Bool {
        guard let ref = referenceQuotes[symbol] else {
            // If no external reference feed is active for this pair, do not falsely block
            return true
        }
        if (nowMonotonicSec - ref.monotonicArrivalSec) > 3.0 {
            return false
        }
        let maxDeviation = max(1.5 * atr1m, 1e-9)
        return abs(quotexPrice - ref.midPrice) <= maxDeviation
    }

    // MARK: - Deriv Public WS
    public func subscribeDerivTick(for quotexSymbol: String, onTick: @escaping @Sendable (TickEvent) async -> Void) async {
        guard let derivSym = Self.derivSymbol(for: quotexSymbol) else { return }
        guard !subscribedDerivSymbols.contains(derivSym) else { return }
        guard consumeDerivBudget() else { return }

        if derivSocketTask == nil,
           let url = URL(string: "wss://api.derivws.com/trading/v1/options/ws/public") {
            let task = session.webSocketTask(with: url)
            task.resume()
            derivSocketTask = task
            Task { [weak self] in
                await self?.listenDeriv(onTick: onTick)
            }
        }
        subscribedDerivSymbols.insert(derivSym)
        let sub = "{\"ticks\":\"\(derivSym)\",\"subscribe\":1}"
        try? await derivSocketTask?.send(.string(sub))
    }

    public func disconnectSecondaryFeeds() {
        derivSocketTask?.cancel(with: .normalClosure, reason: nil)
        derivSocketTask = nil
        subscribedDerivSymbols.removeAll()
        binanceSocketTask?.cancel(with: .normalClosure, reason: nil)
        binanceSocketTask = nil
    }

    private func consumeDerivBudget() -> Bool {
        let now = ServerClockSync.currentMonotonicSeconds()
        derivRequestTimestamps.removeAll { (now - $0) > 60.0 }
        guard derivRequestTimestamps.count < maxDerivRequestsPerMinute else { return false }
        derivRequestTimestamps.append(now)
        return true
    }

    private func listenDeriv(onTick: @escaping @Sendable (TickEvent) async -> Void) async {
        while !Task.isCancelled, let task = derivSocketTask {
            do {
                let msg = try await task.receive()
                if case .string(let text) = msg,
                   let data = text.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let tick = json["tick"] as? [String: Any],
                   let sym = tick["symbol"] as? String,
                   let quote = tick["quote"] as? Double,
                   let epoch = tick["epoch"] as? Double {
                    let cleanSym = sym.replacingOccurrences(of: "frx", with: "")
                    let monotonic = ServerClockSync.currentMonotonicSeconds()
                    referenceQuotes[cleanSym] = ReferenceQuote(symbol: cleanSym, midPrice: quote, monotonicArrivalSec: monotonic)
                    await onTick(TickEvent(
                        symbol: cleanSym,
                        serverTimestamp: epoch,
                        monotonicArrivalSec: monotonic,
                        price: quote,
                        source: .derivReference
                    ))
                }
            } catch {
                break
            }
        }
    }

    // MARK: - ForexFactory Weekly News Blackout (+/- 15 min High-Impact)
    public func refreshForexFactoryNewsIfNeeded(nowEpoch: TimeInterval = Date().timeIntervalSince1970) async {
        if (nowEpoch - lastNewsFetchTime) < 3600.0 && !cachedNews.isEmpty {
            return
        }
        let cacheURL = try? RuntimeContainerPaths.cachesDirectory().appendingPathComponent("ff_calendar_thisweek.json")
        if let cacheURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let modDate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modDate) < 3600.0,
           let data = try? Data(contentsOf: cacheURL) {
            cachedNews = Self.parseForexFactoryJSON(data)
            lastNewsFetchTime = nowEpoch
            return
        }

        guard let url = URL(string: "https://nfs.faireconomy.media/ff_calendar_thisweek.json") else { return }
        if let (data, _) = try? await session.data(from: url) {
            if let cacheURL { try? data.write(to: cacheURL, options: .atomic) }
            cachedNews = Self.parseForexFactoryJSON(data)
            lastNewsFetchTime = nowEpoch
        }
    }

    public func injectNewsEventsForTesting(_ events: [NewsBlackoutEvent]) {
        cachedNews = events
        lastNewsFetchTime = Date().timeIntervalSince1970
    }

    public func isInHighImpactNewsBlackout(symbol: String, marketKind: MarketKind, serverEpoch: TimeInterval) -> Bool {
        guard marketKind == .live else { return false }
        let currencies = Self.extractCurrencies(from: symbol)
        guard !currencies.isEmpty else { return false }
        let windowSec: TimeInterval = 15.0 * 60.0
        for ev in cachedNews {
            guard ev.impact.lowercased() == "high" else { continue }
            if currencies.contains(ev.currency.uppercased()) && abs(serverEpoch - ev.timestamp) <= windowSec {
                return true
            }
        }
        return false
    }

    private static func extractCurrencies(from symbol: String) -> Set<String> {
        let clean = symbol
            .replacingOccurrences(of: "_otc", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "/", with: "")
            .uppercased()
        guard clean.count >= 6 else { return [] }
        let base = String(clean.prefix(3))
        let quote = String(clean.dropFirst(3).prefix(3))
        return [base, quote]
    }

    private static func parseForexFactoryJSON(_ data: Data) -> [NewsBlackoutEvent] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        let iso = ISO8601DateFormatter()
        var out: [NewsBlackoutEvent] = []
        for item in arr {
            guard let title = item["title"] as? String,
                  let country = item["country"] as? String,
                  let impact = item["impact"] as? String,
                  let dateStr = item["date"] as? String,
                  let date = iso.date(from: dateStr) else { continue }
            out.append(NewsBlackoutEvent(title: title, currency: country, impact: impact, timestamp: date.timeIntervalSince1970))
        }
        return out
    }
}

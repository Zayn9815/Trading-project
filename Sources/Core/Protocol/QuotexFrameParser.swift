import Foundation

public actor QuotexFrameParser {
    private struct PendingBinaryHeader: Sendable {
        let eventName: String
        let expectedAttachments: Int
    }

    private var pendingBinaryQueue: [PendingBinaryHeader] = []
    private var lastTickTimestampBySymbol: [String: TimeInterval] = [:]
    private var lastTickPriceBySymbol: [String: Double] = [:]
    private let maxPendingBinaryQueue = 64
    private var config: ProtocolConfig
    private var activePingSentMonotonic: Double?

    public init(config: ProtocolConfig = ProtocolConfig()) {
        self.config = config
    }

    public func resetSessionState() {
        pendingBinaryQueue.removeAll()
        activePingSentMonotonic = nil
        lastTickTimestampBySymbol.removeAll()
        lastTickPriceBySymbol.removeAll()
    }

    public static func normalizeSymbol(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        let isOTC = lower.contains("otc")
        var core = trimmed
            .replacingOccurrences(of: "(otc)", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "_otc", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "-otc", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: " otc", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
        if core.hasPrefix("OTC") && core.count > 6 { core = String(core.dropFirst(3)) }
        if core.hasSuffix("OTC") && core.count > 6 { core = String(core.dropLast(3)) }
        return isOTC ? "\(core)_otc" : core
    }

    private static func normalizeEpochSeconds(_ raw: Double) -> TimeInterval? {
        guard raw.isFinite, raw > 0 else { return nil }
        let sec = raw > 1e12 ? (raw / 1000.0) : raw
        guard sec >= 1_500_000_000, sec < 4_102_444_800 else { return nil }
        return sec
    }

    public func updateConfig(_ newConfig: ProtocolConfig) { self.config = newConfig }
    public func noteEngineIOPingSent(at monotonicSec: Double) { activePingSentMonotonic = monotonicSec }
    public func pendingBinaryCount() -> Int { pendingBinaryQueue.count }

    public func parseTextFrame(_ frame: String, monotonicArrivalSec: Double, tickSource: TickSource = .sniffer) -> [QXPassiveEvent] {
        if frame == "3" {
            if let sent = activePingSentMonotonic {
                activePingSentMonotonic = nil
                return [.engineIOPong(rttSeconds: max(0.0, monotonicArrivalSec - sent))]
            }
            return []
        }

        if frame.hasPrefix("451-") {
            let jsonPart = String(frame.dropFirst(4))
            guard let data = jsonPart.data(using: .utf8),
                  let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  let eventName = array.first as? String else {
                return [.parseAnomaly(eventName: "451-", detail: "Malformed 451- binary header")]
            }
            if pendingBinaryQueue.count >= maxPendingBinaryQueue {
                pendingBinaryQueue.removeFirst()
            }
            pendingBinaryQueue.append(PendingBinaryHeader(eventName: eventName, expectedAttachments: 1))
            return []
        }

        if frame.hasPrefix("42") {
            let jsonPart = String(frame.dropFirst(2))
            guard let data = jsonPart.data(using: .utf8),
                  let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  let eventName = array.first as? String else {
                return [.parseAnomaly(eventName: "42", detail: "Malformed 42 Socket.IO event array")]
            }
            let payload: Any = array.count > 1 ? array[1] : NSNull()
            return decodeEvent(name: eventName, payload: payload, monotonicArrivalSec: monotonicArrivalSec, tickSource: tickSource)
        }

        return []
    }

    public func parseBinaryFrame(_ rawData: Data, monotonicArrivalSec: Double, tickSource: TickSource = .sniffer) -> [QXPassiveEvent] {
        guard !pendingBinaryQueue.isEmpty else {
            return [.parseAnomaly(eventName: "binary", detail: "Received binary frame with empty 451- FIFO queue")]
        }
        let header = pendingBinaryQueue.removeFirst()
        let payloadData: Data = (rawData.first == 0x04) ? rawData.dropFirst() : rawData
        guard let jsonObject = try? JSONSerialization.jsonObject(with: payloadData) else {
            return [.parseAnomaly(eventName: header.eventName, detail: "Failed to decode JSON inside binary attachment")]
        }
        return decodeEvent(name: header.eventName, payload: jsonObject, monotonicArrivalSec: monotonicArrivalSec, tickSource: tickSource)
    }

    private func decodeEvent(name: String, payload: Any, monotonicArrivalSec: Double, tickSource: TickSource) -> [QXPassiveEvent] {
        switch name {
        case "s_authorization":
            if let dict = payload as? [String: Any] {
                let ssid = (dict["ssid"] as? String) ?? (dict["token"] as? String) ?? ""
                let isDemo = (dict["isDemo"] as? Int == 1) || (dict["isDemo"] as? Bool == true)
                return [.authenticated(ssid: ssid, isDemo: isDemo)]
            }
            return [.authenticated(ssid: "", isDemo: true)]
        case "authorization/reject":
            return [.authRejected]
        case "balance/list", "s_balance/list":
            if let dict = payload as? [String: Any] {
                let live = Self.asDouble(dict["liveBalance"]) ?? Self.asDouble(dict["realBalance"]) ?? 0.0
                let demo = Self.asDouble(dict["demoBalance"]) ?? 0.0
                let isDemo = (dict["isDemo"] as? Int == 1) || (dict["isDemo"] as? Bool == true)
                return [.balanceUpdated(liveBalance: live, demoBalance: demo, isDemoActive: isDemo)]
            }
            return []
        case "instruments/list":
            return decodeInstrumentsList(payload)
        case "quotes/stream":
            return decodeQuotesStream(payload, monotonicArrivalSec: monotonicArrivalSec, tickSource: tickSource)
        case "depth":
            return decodeDepthSentiment(payload)
        case "history/load", "history/list/v2":
            return decodeHistoryChunk(payload)
        case "settings/apply":
            return decodeSettingsApply(payload)
        case "orders/opened":
            return decodeOrderOpened(payload)
        case "orders/close":
            return decodeOrderClosed(payload)
        default:
            return []
        }
    }

    private func decodeInstrumentsList(_ payload: Any) -> [QXPassiveEvent] {
        guard let rows = payload as? [[Any]], !rows.isEmpty else {
            return [.parseAnomaly(eventName: "instruments/list", detail: "Expected non-empty array of instrument rows")]
        }
        let now = Date().timeIntervalSince1970
        var instruments: [InstrumentInfo] = []
        instruments.reserveCapacity(rows.count)
        for row in rows {
            let maxIdx = max(0, config.colSymbol, config.colDisplayName, config.colStandardPayout, config.colIsOpen, config.colTurboPayout)
            guard row.count > maxIdx else {
                return [.parseAnomaly(eventName: "instruments/list", detail: "Row length \(row.count) shorter than required column index \(maxIdx)")]
            }
            let numericID = Self.asInt(row[0]) ?? 0
            guard let symbol = row[config.colSymbol] as? String, !symbol.isEmpty else {
                return [.parseAnomaly(eventName: "instruments/list", detail: "Missing or empty symbol at col \(config.colSymbol)")]
            }
            let displayName = (row[config.colDisplayName] as? String) ?? symbol
            guard let isOpen = Self.asStrictBool(row[config.colIsOpen]) else {
                return [.parseAnomaly(eventName: "instruments/list", detail: "Non-boolean isOpen at col \(config.colIsOpen) for \(symbol)")]
            }
            guard let standardPayout = Self.asDouble(row[config.colStandardPayout]),
                  let turboPayout = Self.asDouble(row[config.colTurboPayout]),
                  (1.0...100.0).contains(standardPayout),
                  (1.0...100.0).contains(turboPayout) else {
                return [.parseAnomaly(eventName: "instruments/list", detail: "Payout out of 1...100 range for \(symbol)")]
            }
            let isOTC = symbol.lowercased().contains("otc") || displayName.lowercased().contains("(otc)")
            instruments.append(InstrumentInfo(
                numericID: numericID,
                symbol: symbol,
                displayName: displayName,
                marketKind: isOTC ? .otc : .live,
                isOpen: isOpen,
                standardPayoutPct: standardPayout,
                turboPayoutPct: turboPayout,
                updatedAt: now
            ))
        }
        return [.instrumentsList(instruments)]
    }

    private func decodeQuotesStream(_ payload: Any, monotonicArrivalSec: Double, tickSource: TickSource) -> [QXPassiveEvent] {
        var rawTicks: [(symbol: String, ts: TimeInterval, price: Double)] = []
        func collect(_ row: [Any]) {
            guard row.count >= 3,
                  let rawSym = row[0] as? String,
                  let rawTs = Self.asDouble(row[1]),
                  let ts = Self.normalizeEpochSeconds(rawTs),
                  let price = Self.asDouble(row[2]),
                  price.isFinite, price > 0 else { return }
            let symbol = Self.normalizeSymbol(rawSym)
            guard !symbol.isEmpty else { return }
            rawTicks.append((symbol: symbol, ts: ts, price: price))
        }
        if let rows = payload as? [[Any]] {
            for row in rows { collect(row) }
        } else if let row = payload as? [Any] {
            collect(row)
        }
        guard !rawTicks.isEmpty else { return [] }
        rawTicks.sort { lhs, rhs in
            if lhs.symbol == rhs.symbol { return lhs.ts < rhs.ts }
            return lhs.symbol < rhs.symbol
        }
        var events: [QXPassiveEvent] = []
        events.reserveCapacity(rawTicks.count)
        for item in rawTicks {
            if let lastTs = lastTickTimestampBySymbol[item.symbol] {
                if item.ts < lastTs { continue }
                if item.ts == lastTs, lastTickPriceBySymbol[item.symbol] == item.price { continue }
            }
            lastTickTimestampBySymbol[item.symbol] = item.ts
            lastTickPriceBySymbol[item.symbol] = item.price
            events.append(.tick(TickEvent(
                symbol: item.symbol,
                serverTimestamp: item.ts,
                monotonicArrivalSec: monotonicArrivalSec,
                price: item.price,
                source: tickSource
            )))
        }
        return events
    }

    private func decodeDepthSentiment(_ payload: Any) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any],
              let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String) else { return [] }
        if let ratio = Self.asDouble(dict["callRatio"]) ?? Self.asDouble(dict["buyRatio"]) {
            let clamped = min(max(ratio > 1.0 ? ratio / 100.0 : ratio, 0.0), 1.0)
            return [.depthSentimentUpdated(symbol: symbol, callRatio: clamped)]
        }
        if let buy = Self.asDouble(dict["buy"]) ?? Self.asDouble(dict["call"]),
           let sell = Self.asDouble(dict["sell"]) ?? Self.asDouble(dict["put"]),
           (buy + sell) > 0 {
            return [.depthSentimentUpdated(symbol: symbol, callRatio: min(max(buy / (buy + sell), 0.0), 1.0))]
        }
        return []
    }

    private func decodeHistoryChunk(_ payload: Any) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any],
              let rawSym = (dict["asset"] as? String) ?? (dict["symbol"] as? String) else {
            return [.parseAnomaly(eventName: "history/load", detail: "Missing symbol in history payload")]
        }
        let symbol = Self.normalizeSymbol(rawSym)
        guard !symbol.isEmpty else {
            return [.parseAnomaly(eventName: "history/load", detail: "Empty normalized symbol in history payload")]
        }
        let period = Self.asInt(dict["period"]) ?? 60
        let tf = Timeframe(rawValue: period) ?? .m1
        let periodSec = Double(tf.rawValue)
        let index = Self.asInt64(dict["index"]) ?? 0
        let rawRows = (dict["history"] as? [[Any]]) ?? (dict["data"] as? [[Any]]) ?? (dict["candles"] as? [[Any]]) ?? []

        var barsByOpenTime: [TimeInterval: ClosedCandle] = [:]
        barsByOpenTime.reserveCapacity(rawRows.count)

        for row in rawRows {
            guard row.count >= 5,
                  let rawTs = Self.asDouble(row[0]),
                  let ts = Self.normalizeEpochSeconds(rawTs),
                  let v1 = Self.asDouble(row[1]),
                  let v2 = Self.asDouble(row[2]),
                  let v3 = Self.asDouble(row[3]),
                  let v4 = Self.asDouble(row[4]),
                  v1.isFinite, v2.isFinite, v3.isFinite, v4.isFinite,
                  v1 > 0, v2 > 0, v3 > 0, v4 > 0 else { continue }
            let open = v1
            let trueHigh = max(v1, v2, v3, v4)
            let trueLow = min(v1, v2, v3, v4)
            let isStandardOHLC = (v2 == trueHigh && v3 == trueLow && !(v3 == trueHigh && v4 == trueLow))
            let close = isStandardOHLC ? v4 : v2
            let alignedOpenTime = floor(ts / periodSec) * periodSec
            barsByOpenTime[alignedOpenTime] = ClosedCandle(
                symbol: symbol, timeframe: tf, openTime: alignedOpenTime,
                open: open, high: trueHigh, low: trueLow, close: close,
                payoutPct: nil, payoutSource: .syntheticFallback
            )
        }
        let sortedBars = barsByOpenTime.values.sorted { $0.openTime < $1.openTime }
        return [.historyChunk(symbol: symbol, timeframe: tf, index: index, bars: sortedBars)]
    }

    private func decodeSettingsApply(_ payload: Any) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any] else { return [] }
        var events: [QXPassiveEvent] = []
        if let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String), !symbol.isEmpty {
            events.append(.activeChartSymbolChanged(symbol: symbol))
            let expiryTs = Self.asDouble(dict["time"]) ?? Self.asDouble(dict["expiry"]) ?? 0
            let isTimer = (dict["isTimer"] as? Bool == true) || ((dict["mode"] as? String)?.lowercased() == "timer")
            let duration = Self.asInt(dict["duration"]) ?? Self.asInt(dict["period"])
            events.append(.uiSettingsApplied(symbol: symbol, expiryTimestamp: expiryTs, expiryMode: isTimer ? .timer : .time, durationSeconds: duration))
        }
        return events
    }

    private func decodeOrderOpened(_ payload: Any) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any],
              let orderID = (dict["id"] as? String) ?? (Self.asInt64(dict["id"]).map(String.init)),
              let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String),
              let stake = Self.asDouble(dict["amount"]) ?? Self.asDouble(dict["stake"]),
              let openTime = Self.asDouble(dict["openTime"]) ?? Self.asDouble(dict["openTimestamp"]),
              let expiryTime = Self.asDouble(dict["closeTime"]) ?? Self.asDouble(dict["closeTimestamp"]) else {
            return [.parseAnomaly(eventName: "orders/opened", detail: "Missing mandatory fields in orders/opened")]
        }
        let dirRaw = ((dict["command"] as? String) ?? (dict["direction"] as? String) ?? "call").lowercased()
        let direction: TradeDirection = (dirRaw == "put" || dirRaw == "sell" || dirRaw == "down") ? .put : .call
        let isDemo = (dict["isDemo"] as? Int == 1) || (dict["isDemo"] as? Bool == true)
        return [.orderOpened(orderID: orderID, symbol: symbol, direction: direction, stake: stake, openTime: openTime, expiryTime: expiryTime, isDemo: isDemo)]
    }

    private func decodeOrderClosed(_ payload: Any) -> [QXPassiveEvent] {
        if let deals = (payload as? [String: Any])?["deals"] as? [[Any]] {
            var events: [QXPassiveEvent] = []
            for d in deals where d.count >= 3 {
                if let id = (d[0] as? String) ?? Self.asInt64(d[0]).map(String.init), let profit = Self.asDouble(d[1]) {
                    let isDemo = (d.count > 3 ? (Self.asStrictBool(d[3]) ?? true) : true)
                    events.append(.orderClosed(orderID: id, profit: profit, isWin: profit > 0, isDemo: isDemo))
                }
            }
            return events.isEmpty ? [.parseAnomaly(eventName: "orders/close", detail: "Unparseable deals array")] : events
        }
        guard let dict = payload as? [String: Any],
              let orderID = (dict["id"] as? String) ?? (Self.asInt64(dict["id"]).map(String.init)),
              let profit = Self.asDouble(dict["profit"]) else {
            return [.parseAnomaly(eventName: "orders/close", detail: "Missing id or profit in orders/close")]
        }
        let isDemo = (dict["isDemo"] as? Int == 1) || (dict["isDemo"] as? Bool == true)
        return [.orderClosed(orderID: orderID, profit: profit, isWin: profit > 0, isDemo: isDemo)]
    }

    private static func asDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let i64 = value as? Int64 { return Double(i64) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private static func asInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d) }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func asInt64(_ value: Any?) -> Int64? {
        if let i = value as? Int64 { return i }
        if let i = value as? Int { return Int64(i) }
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String { return Int64(s) }
        return nil
    }

    private static func asStrictBool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        return nil
    }
}

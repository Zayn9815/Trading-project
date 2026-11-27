import Foundation

/// Stateful Engine.IO v3 / Socket.IO v2 passive frame parser with deterministic FIFO
/// `451-` binary placeholder binding. Strictly read-only: never builds or mutates order frames.
public actor QuotexFrameParser {
    private struct PendingBinaryHeader: Sendable {
        let eventName: String
        let expectedAttachments: Int
    }

    private var pendingBinaryQueue: [PendingBinaryHeader] = []
    private var config: ProtocolConfig
    private var activePingSentMonotonic: Double?

    public init(config: ProtocolConfig = ProtocolConfig()) {
        self.config = config
    }

    public func updateConfig(_ newConfig: ProtocolConfig) {
        self.config = newConfig
    }

    public func noteEngineIOPingSent(at monotonicSec: Double) {
        activePingSentMonotonic = monotonicSec
    }

    public func pendingBinaryCount() -> Int {
        pendingBinaryQueue.count
    }

    /// Parses an inbound Engine.IO v3 text frame (`0`, `2`, `3`, `40`, `42[...]`, `451-[...]`).
    public func parseTextFrame(
        _ frame: String,
        monotonicArrivalSec: Double,
        tickSource: TickSource = .sniffer
    ) -> [QXPassiveEvent] {
        if frame == "3" {
            if let sent = activePingSentMonotonic {
                activePingSentMonotonic = nil
                let rtt = max(0.0, monotonicArrivalSec - sent)
                return [.engineIOPong(rttSeconds: rtt)]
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
            return decodeEvent(
                name: eventName,
                payload: payload,
                monotonicArrivalSec: monotonicArrivalSec,
                tickSource: tickSource
            )
        }

        return []
    }

    /// Parses an inbound binary frame belonging to the oldest queued `451-` header (FIFO).
    public func parseBinaryFrame(
        _ rawData: Data,
        monotonicArrivalSec: Double,
        tickSource: TickSource = .sniffer
    ) -> [QXPassiveEvent] {
        guard !pendingBinaryQueue.isEmpty else {
            return [.parseAnomaly(eventName: "binary", detail: "Received binary frame with empty 451- FIFO queue")]
        }
        let header = pendingBinaryQueue.removeFirst()

        // Strip leading Socket.IO binary packet marker byte 0x04 if present
        let payloadData: Data
        if let firstByte = rawData.first, firstByte == 0x04 {
            payloadData = rawData.dropFirst()
        } else {
            payloadData = rawData
        }

        guard let jsonObject = try? JSONSerialization.jsonObject(with: payloadData) else {
            return [.parseAnomaly(eventName: header.eventName, detail: "Failed to decode JSON inside binary attachment")]
        }

        return decodeEvent(
            name: header.eventName,
            payload: jsonObject,
            monotonicArrivalSec: monotonicArrivalSec,
            tickSource: tickSource
        )
    }

    private func decodeEvent(
        name: String,
        payload: Any,
        monotonicArrivalSec: Double,
        tickSource: TickSource
    ) -> [QXPassiveEvent] {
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
        var events: [QXPassiveEvent] = []
        if let rows = payload as? [[Any]] {
            for row in rows where row.count >= 3 {
                if let symbol = row[0] as? String,
                   let ts = Self.asDouble(row[1]),
                   let price = Self.asDouble(row[2]),
                   price.isFinite, price > 0 {
                    events.append(.tick(TickEvent(
                        symbol: symbol,
                        serverTimestamp: ts,
                        monotonicArrivalSec: monotonicArrivalSec,
                        price: price,
                        source: tickSource
                    )))
                }
            }
        } else if let row = payload as? [Any], row.count >= 3,
                  let symbol = row[0] as? String,
                  let ts = Self.asDouble(row[1]),
                  let price = Self.asDouble(row[2]),
                  price.isFinite, price > 0 {
            events.append(.tick(TickEvent(
                symbol: symbol,
                serverTimestamp: ts,
                monotonicArrivalSec: monotonicArrivalSec,
                price: price,
                source: tickSource
            )))
        }
        return events
    }

    private func decodeDepthSentiment(_ payload: Any) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any],
              let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String) else {
            return []
        }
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
              let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String) else {
            return [.parseAnomaly(eventName: "history/load", detail: "Missing symbol in history payload")]
        }
        let period = Self.asInt(dict["period"]) ?? 60
        let tf = Timeframe(rawValue: period) ?? .m1
        let index = Self.asInt64(dict["index"]) ?? 0

        let rawRows = (dict["history"] as? [[Any]])
            ?? (dict["data"] as? [[Any]])
            ?? (dict["candles"] as? [[Any]])
            ?? []

        var bars: [ClosedCandle] = []
        bars.reserveCapacity(rawRows.count)

        for row in rawRows {
            if row.count >= 5,
               let ts = Self.asDouble(row[0]),
               let open = Self.asDouble(row[1]),
               let close = Self.asDouble(row[2]),
               let high = Self.asDouble(row[3]),
               let low = Self.asDouble(row[4]),
               open > 0, high > 0, low > 0, close > 0 {
                // Quotex history rows can be [ts, open, close, high, low] or [ts, open, high, low, close]
                let trueHigh = max(open, close, high, low)
                let trueLow = min(open, close, high, low)
                bars.append(ClosedCandle(
                    symbol: symbol,
                    timeframe: tf,
                    openTime: ts,
                    open: open,
                    high: trueHigh,
                    low: trueLow,
                    close: close,
                    payoutPct: nil,
                    payoutSource: .syntheticFallback
                ))
            }
        }

        return [.historyChunk(symbol: symbol, timeframe: tf, index: index, bars: bars)]
    }

    private func decodeSettingsApply(_ payload: Any) -> [QXPassiveEvent] {
        guard let dict = payload as? [String: Any] else { return [] }
        var events: [QXPassiveEvent] = []
        if let symbol = (dict["asset"] as? String) ?? (dict["symbol"] as? String), !symbol.isEmpty {
            events.append(.activeChartSymbolChanged(symbol: symbol))
            let expiryTs = Self.asDouble(dict["time"]) ?? Self.asDouble(dict["expiry"]) ?? 0
            let isTimer = (dict["isTimer"] as? Bool == true) || ((dict["mode"] as? String)?.lowercased() == "timer")
            let duration = Self.asInt(dict["duration"]) ?? Self.asInt(dict["period"])
            events.append(.uiSettingsApplied(
                symbol: symbol,
                expiryTimestamp: expiryTs,
                expiryMode: isTimer ? .timer : .time,
                durationSeconds: duration
            ))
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
        return [.orderOpened(
            orderID: orderID,
            symbol: symbol,
            direction: direction,
            stake: stake,
            openTime: openTime,
            expiryTime: expiryTime,
            isDemo: isDemo
        )]
    }

    private func decodeOrderClosed(_ payload: Any) -> [QXPassiveEvent] {
        if let deals = (payload as? [String: Any])?["deals"] as? [[Any]] {
            var events: [QXPassiveEvent] = []
            for d in deals where d.count >= 3 {
                if let id = (d[0] as? String) ?? Self.asInt64(d[0]).map(String.init),
                   let profit = Self.asDouble(d[1]) {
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
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return n.boolValue
        }
        return nil
    }
}

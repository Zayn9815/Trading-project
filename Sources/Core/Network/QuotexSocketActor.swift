import Foundation

public actor QuotexSocketActor {
    public enum ConnectionState: String, Sendable, Equatable {
        case idle
        case connecting
        case connected
        case reconnecting
    }

    private var state: ConnectionState = .idle
    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession?
    private var receiveTask: Task<Void, Never>?
    private var outboundFramesSentCount: Int = 0
    private let frameParser: QuotexFrameParser
    private var onEvents: (@Sendable ([QXPassiveEvent]) async -> Void)?

    public init(
        frameParser: QuotexFrameParser,
        onEvents: (@Sendable ([QXPassiveEvent]) async -> Void)? = nil
    ) {
        self.frameParser = frameParser
        self.onEvents = onEvents
    }

    public func setEventHandler(_ handler: @escaping @Sendable ([QXPassiveEvent]) async -> Void) {
        self.onEvents = handler
    }

    public func currentState() -> ConnectionState {
        state
    }

    public func outboundFrameCount() -> Int {
        outboundFramesSentCount
    }

    public func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        session?.invalidateAndCancel()
        session = nil
        state = .idle
    }

    public func connectIfPermitted(
        scanMode: ScanMode,
        config: ProtocolConfig,
        ssid: String?
    ) {
        guard scanMode == .watchlist && config.enableExperimentalMarketDataSubscriptions
            || config.enableExperimentalBackgroundRelay else {
            disconnect()
            return
        }
        guard state == .idle || state == .reconnecting else { return }
        guard let url = URL(string: "wss://ws2.\(config.activeMirrorHost)/socket.io/?EIO=3&transport=websocket") else {
            return
        }

        state = .connecting
        let cfg = URLSessionConfiguration.ephemeral
        let urlSession = URLSession(configuration: cfg)
        let task = urlSession.webSocketTask(with: url)
        self.session = urlSession
        self.webSocketTask = task
        task.resume()
        state = .connected

        if let ssid, !ssid.isEmpty {
            let authFrame = "42[\"authorization\",{\"session\":\"\(ssid)\",\"isDemo\":1}]"
            Task { await self.sendMarketDataFrame(authFrame) }
        }

        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
    }

    public func subscribeMarketDataPairs(
        symbols: [String],
        scanMode: ScanMode,
        config: ProtocolConfig
    ) async {
        guard scanMode == .watchlist, config.enableExperimentalMarketDataSubscriptions, state == .connected else {
            return
        }
        for symbol in symbols {
            let frame = "42[\"instruments/update\",{\"asset\":\"\(symbol)\",\"period\":60}]"
            await sendMarketDataFrame(frame)
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    public func requestHistoryChunk(
        symbol: String,
        period: Int,
        offset: Int,
        endTime: TimeInterval,
        index: Int64,
        config: ProtocolConfig
    ) async {
        guard config.enableExperimentalMarketDataSubscriptions || config.enableExperimentalBackgroundRelay else {
            return
        }
        guard state == .connected else { return }
        let frame = "42[\"history/load\",{\"asset\":\"\(symbol)\",\"index\":\(index),\"time\":\(Int64(endTime)),\"offset\":\(offset),\"period\":\(period)}]"
        await sendMarketDataFrame(frame)
    }

    private func sendMarketDataFrame(_ text: String) async {
        let lower = text.lowercased()
        let forbidden = ["orders/open", "order/open", "trade/open", "deal/open", "\"amount\"", "\"stake\""]
        for token in forbidden where lower.contains(token) {
            return
        }
        guard let webSocketTask else { return }
        outboundFramesSentCount += 1
        try? await webSocketTask.send(.string(text))
    }

    private func receiveLoop() async {
        while !Task.isCancelled, let task = webSocketTask {
            do {
                let message = try await task.receive()
                let monotonic = ServerClockSync.currentMonotonicSeconds()
                switch message {
                case .string(let text):
                    let events = await frameParser.parseTextFrame(text, monotonicArrivalSec: monotonic, tickSource: .relay)
                    if !events.isEmpty { await onEvents?(events) }
                case .data(let data):
                    let events = await frameParser.parseBinaryFrame(data, monotonicArrivalSec: monotonic, tickSource: .relay)
                    if !events.isEmpty { await onEvents?(events) }
                @unknown default:
                    break
                }
            } catch {
                state = .reconnecting
                break
            }
        }
    }
}

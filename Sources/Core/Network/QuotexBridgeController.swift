import Foundation
import WebKit
import Combine

/// Weak proxy to break the retain cycle between `WKUserContentController` and `QuotexBridgeController`.
private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: QuotexBridgeController?

    init(target: QuotexBridgeController) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handleScriptMessage(message)
    }
}

/// Single `@MainActor` owner of the persistent Quotex `WKWebView`.
/// Lives across tab switches so WebKit never suspends or drops the passive Quotex socket.
@MainActor
public final class QuotexBridgeController: NSObject, ObservableObject, WKNavigationDelegate {
    public let webView: WKWebView
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var currentHost: String
    @Published public private(set) var activeSymbol: String?

    private let frameParser: QuotexFrameParser
    private let configStore: ProtocolConfigStore
    private let onEvents: @Sendable ([QXPassiveEvent]) async -> Void
    private var proxy: WeakScriptMessageProxy?
    private var isCleanedUp = false

    public init(
        initialHost: String = "qxbroker.com",
        frameParser: QuotexFrameParser,
        configStore: ProtocolConfigStore,
        onEvents: @escaping @Sendable ([QXPassiveEvent]) async -> Void
    ) {
        self.currentHost = initialHost
        self.frameParser = frameParser
        self.configStore = configStore
        self.onEvents = onEvents

        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let userContentController = WKUserContentController()
        if let snifferURL = Bundle.main.url(forResource: "WebSocketSniffer", withExtension: "js"),
           let source = try? String(contentsOf: snifferURL, encoding: .utf8) {
            let script = WKUserScript(
                source: source,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            )
            userContentController.addUserScript(script)
        }
        configuration.userContentController = userContentController

        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()

        let weakProxy = WeakScriptMessageProxy(target: self)
        self.proxy = weakProxy
        userContentController.add(weakProxy, contentWorld: .page, name: "qxTelemetry")
        self.webView.navigationDelegate = self
        self.webView.isOpaque = false
        self.webView.backgroundColor = .clear
        self.webView.scrollView.backgroundColor = .clear
    }

    public func loadActiveMirror() {
        let host = currentHost
        if let url = URL(string: "https://\(host)/en/trade") {
            webView.load(URLRequest(url: url))
        }
    }

    public func switchMirrorHost(_ host: String) {
        currentHost = host
        loadActiveMirror()
    }

    /// Manually switches the displayed Quotex chart tab when the user taps a Watchlist HUD card.
    /// Executes strictly in `WKContentWorld.defaultClient` and NEVER touches Call/Put or stake inputs.
    public func switchDisplayedAsset(displayName: String, marketKind: MarketKind) async -> Bool {
        let cfg = await configStore.currentConfig()
        guard let helperURL = Bundle.main.url(forResource: "AssetSwitchHelper", withExtension: "js"),
              let helperSource = try? String(contentsOf: helperURL, encoding: .utf8) else {
            return false
        }
        let body = """
        const fn = \(helperSource);
        return await fn(targetDisplayName, isOTC, addButtonSelector, searchInputSelector);
        """
        do {
            let result = try await webView.callAsyncJavaScript(
                body,
                arguments: [
                    "targetDisplayName": displayName,
                    "isOTC": marketKind == .otc,
                    "addButtonSelector": cfg.assetAddButtonSelector,
                    "searchInputSelector": cfg.assetSearchInputSelector
                ],
                in: nil,
                contentWorld: .defaultClient
            )
            if let dict = result as? [String: Any], let ok = dict["ok"] as? Bool {
                return ok
            }
            return false
        } catch {
            return false
        }
    }

    public func teardown() {
        guard !isCleanedUp else { return }
        isCleanedUp = true
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "qxTelemetry", contentWorld: .page)
        webView.navigationDelegate = nil
    }

    // MARK: - Jetsam Recovery
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isConnected = false
        loadActiveMirror()
    }

    // MARK: - Passive Telemetry Ingestion
    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard message.name == "qxTelemetry",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            return
        }
        let monotonicSec = ServerClockSync.currentMonotonicSeconds()

        switch type {
        case "ws_open":
            isConnected = true
        case "ws_close":
            isConnected = false
        case "text":
            guard let frame = body["data"] as? String else { return }
            Task {
                await configStore.appendRawFrame(direction: "IN-TXT", eventName: Self.extractEventHint(frame), payloadPreview: frame)
                let events = await frameParser.parseTextFrame(frame, monotonicArrivalSec: monotonicSec, tickSource: .sniffer)
                if !events.isEmpty {
                    await self.dispatchParsedEvents(events)
                }
            }
        case "binary":
            guard let b64 = body["base64"] as? String, let data = Data(base64Encoded: b64) else { return }
            Task {
                await configStore.appendRawFrame(direction: "IN-BIN", eventName: "451-attachment", payloadPreview: "\(data.count) bytes")
                let events = await frameParser.parseBinaryFrame(data, monotonicArrivalSec: monotonicSec, tickSource: .sniffer)
                if !events.isEmpty {
                    await self.dispatchParsedEvents(events)
                }
            }
        case "dom_sentiment":
            if let sym = body["symbol"] as? String, !sym.isEmpty,
               let ratio = body["callRatio"] as? Double {
                Task {
                    await onEvents([.depthSentimentUpdated(symbol: sym, callRatio: ratio)])
                }
            }
        default:
            break
        }
    }

    private func dispatchParsedEvents(_ events: [QXPassiveEvent]) async {
        for ev in events {
            if case .activeChartSymbolChanged(let sym) = ev {
                await MainActor.run { self.activeSymbol = sym }
            }
        }
        await onEvents(events)
    }

    private static func extractEventHint(_ frame: String) -> String {
        if frame.hasPrefix("42[\"") || frame.hasPrefix("451-[\"") {
            if let firstQuote = frame.firstIndex(of: "\""),
               let secondQuote = frame[frame.index(after: firstQuote)...].firstIndex(of: "\"") {
                return String(frame[frame.index(after: firstQuote)..<secondQuote])
            }
        }
        return String(frame.prefix(12))
    }
}

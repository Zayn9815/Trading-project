import Foundation
import WebKit
import Combine

@MainActor
public extension QuotexBridgeController {
    static func injectDOMTelemetryReader(into userContentController: WKUserContentController) {
        guard let readerURL = Bundle.main.url(forResource: "DOMTelemetryReader", withExtension: "js"),
              let source = try? String(contentsOf: readerURL, encoding: .utf8) else {
            return
        }
        let script = WKUserScript(
            source: source,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false,
            in: .page
        )
        userContentController.addUserScript(script)
    }

    func captureDOMSnapshot() async -> DOMMarketSnapshot? {
        let jsBody = """
        if (typeof window.__kryosReadDOMSnapshot === "function") {
            return window.__kryosReadDOMSnapshot();
        }
        return null;
        """
        do {
            let result = try await webView.callAsyncJavaScript(
                jsBody,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            guard let dict = result as? [String: Any],
                  let snapshot = DOMMarketSnapshot.from(dictionary: dict) else {
                return nil
            }
            applyCapturedDOMSnapshot(snapshot)
            return snapshot
        } catch {
            return nil
        }
    }

    func ingestDOMSnapshotDictionary(_ snapshotDict: [String: Any]) {
        guard let snapshot = DOMMarketSnapshot.from(dictionary: snapshotDict) else { return }
        applyCapturedDOMSnapshot(snapshot)
    }

    func validateLatestDOMSnapshot(
        using validator: DOMCrossValidator = DOMCrossValidator(),
        activeChartSymbol: String? = nil,
        latestTick: TickEvent? = nil,
        instrument: InstrumentInfo? = nil,
        signalExpiryHorizon: ExpiryHorizon? = nil,
        signalExpiryEpoch: TimeInterval? = nil,
        expectedIsDemo: Bool? = nil
    ) -> DOMValidationResult? {
        guard let snapshot = latestDOMSnapshot else { return nil }
        return validator.validate(
            snapshot: snapshot,
            activeChartSymbol: activeChartSymbol ?? activeSymbol,
            latestTick: latestTick,
            instrument: instrument,
            signalExpiryHorizon: signalExpiryHorizon,
            signalExpiryEpoch: signalExpiryEpoch,
            expectedIsDemo: expectedIsDemo
        )
    }

    private func applyCapturedDOMSnapshot(_ snapshot: DOMMarketSnapshot) {
        self.latestDOMSnapshot = snapshot
        Task { [onEvents] in await onEvents([.domSnapshot(snapshot)]) }

        if let ratio = snapshot.sentimentCallRatio,
           let symbol = snapshot.normalizedSymbol ?? snapshot.activeAssetName,
           !symbol.isEmpty {
            let clamped = min(max(ratio, 0.0), 1.0)
            Task { [weak self] in
                await self?.forwardDOMSentimentEvent(symbol: symbol, callRatio: clamped)
            }
        }
    }

    private func forwardDOMSentimentEvent(symbol: String, callRatio: Double) async {
        await onEvents([.depthSentimentUpdated(symbol: symbol, callRatio: callRatio)])
    }
}

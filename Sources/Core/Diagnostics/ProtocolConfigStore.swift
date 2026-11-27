import Foundation

public struct RawFrameEntry: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let direction: String
    public let eventName: String
    public let preview: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), direction: String, eventName: String, preview: String) {
        self.id = id
        self.timestamp = timestamp
        self.direction = direction
        self.eventName = eventName
        self.preview = preview
    }
}

public struct SpikeChecklistItem: Sendable, Codable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public var verified: Bool
    public var notes: String

    public init(id: String, title: String, verified: Bool = false, notes: String = "") {
        self.id = id
        self.title = title
        self.verified = verified
        self.notes = notes
    }
}

public actor ProtocolConfigStore {
    private var config: ProtocolConfig
    private var rawFrameRing: [RawFrameEntry] = []
    private let maxRingSize = 150
    private var spikeChecklist: [SpikeChecklistItem]
    private var onConfigChanged: (@Sendable (ProtocolConfig) async -> Void)?

    public init(initialConfig: ProtocolConfig = ProtocolConfig()) {
        self.config = initialConfig
        self.spikeChecklist = Self.defaultSpikeChecklist()
    }

    public static func defaultSpikeChecklist() -> [SpikeChecklistItem] {
        [
            SpikeChecklistItem(id: "a", title: "a) WebSocketSniffer.js captures inbound Engine.IO v3 frames passively"),
            SpikeChecklistItem(id: "b", title: "b) 451- binary frames bind deterministically to instruments/list & quotes"),
            SpikeChecklistItem(id: "c", title: "c) instruments/list column indices (1,2,5,14,18) match live broker schema"),
            SpikeChecklistItem(id: "d", title: "d) settings/apply reports active symbol & expiry slot drift <= 5s"),
            SpikeChecklistItem(id: "e", title: "e) verifiedExpirySlots confirmed against live Quotex timer/time menu"),
            SpikeChecklistItem(id: "f", title: "f) orders/opened & orders/close passive telemetry verified on Demo"),
            SpikeChecklistItem(id: "g", title: "g) AssetSwitchHelper.js switches Watchlist pairs without touching Call/Put")
        ]
    }

    public func setPersistenceCallback(_ callback: @escaping @Sendable (ProtocolConfig) async -> Void) {
        self.onConfigChanged = callback
    }

    public func currentConfig() -> ProtocolConfig {
        config
    }

    public func updateConfig(_ transform: @Sendable (inout ProtocolConfig) -> Void) async {
        transform(&config)
        if let onConfigChanged {
            await onConfigChanged(config)
        }
    }

    public func replaceConfig(_ newConfig: ProtocolConfig) async {
        config = newConfig
        if let onConfigChanged {
            await onConfigChanged(config)
        }
    }

    public func appendRawFrame(direction: String, eventName: String, payloadPreview: String) {
        let trimmed = String(payloadPreview.prefix(240))
        rawFrameRing.append(RawFrameEntry(direction: direction, eventName: eventName, preview: trimmed))
        if rawFrameRing.count > maxRingSize {
            rawFrameRing.removeFirst(rawFrameRing.count - maxRingSize)
        }
    }

    public func recentRawFrames() -> [RawFrameEntry] {
        rawFrameRing
    }

    public func clearRawFrames() {
        rawFrameRing.removeAll()
    }

    public func getSpikeChecklist() -> [SpikeChecklistItem] {
        spikeChecklist
    }

    public func updateSpikeItem(id: String, verified: Bool, notes: String) {
        if let idx = spikeChecklist.firstIndex(where: { $0.id == id }) {
            spikeChecklist[idx].verified = verified
            spikeChecklist[idx].notes = notes
        }
    }

    public func restoreSpikeChecklist(_ items: [SpikeChecklistItem]) {
        if !items.isEmpty {
            spikeChecklist = items
        }
    }
}

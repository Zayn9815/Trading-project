import Foundation
import Combine

public struct ThermalPolicy: Sendable, Equatable {
    public let state: ProcessInfo.ThermalState
    public let maxActivePairs: Int
    public let freezeSparklines: Bool
    public let disableBlurGlass: Bool
    public let pauseIntrabar: Bool
    public let pauseStrategyLab: Bool
    public let stopPiPAndAudio: Bool
    public let bootstrapPathsCap: Int

    public static func forState(_ state: ProcessInfo.ThermalState) -> ThermalPolicy {
        switch state {
        case .nominal:
            return ThermalPolicy(
                state: .nominal,
                maxActivePairs: 5,
                freezeSparklines: false,
                disableBlurGlass: false,
                pauseIntrabar: false,
                pauseStrategyLab: false,
                stopPiPAndAudio: false,
                bootstrapPathsCap: 10_000
            )
        case .fair:
            return ThermalPolicy(
                state: .fair,
                maxActivePairs: 3,
                freezeSparklines: true,
                disableBlurGlass: false,
                pauseIntrabar: false,
                pauseStrategyLab: false,
                stopPiPAndAudio: false,
                bootstrapPathsCap: 2_500
            )
        case .serious:
            return ThermalPolicy(
                state: .serious,
                maxActivePairs: 2,
                freezeSparklines: true,
                disableBlurGlass: true,
                pauseIntrabar: true,
                pauseStrategyLab: true,
                stopPiPAndAudio: false,
                bootstrapPathsCap: 2_500
            )
        case .critical:
            return ThermalPolicy(
                state: .critical,
                maxActivePairs: 1,
                freezeSparklines: true,
                disableBlurGlass: true,
                pauseIntrabar: true,
                pauseStrategyLab: true,
                stopPiPAndAudio: true,
                bootstrapPathsCap: 0
            )
        @unknown default:
            return ThermalPolicy(
                state: .fair,
                maxActivePairs: 3,
                freezeSparklines: true,
                disableBlurGlass: false,
                pauseIntrabar: false,
                pauseStrategyLab: false,
                stopPiPAndAudio: false,
                bootstrapPathsCap: 2_500
            )
        }
    }
}

/// Publishes the 4-tier `ProcessInfo.thermalState` policy so effective pair cap obeys `min(userSelectionCount, thermalTierCap)`.
@MainActor
public final class ThermalBudgetMonitor: ObservableObject {
    @Published public private(set) var policy: ThermalPolicy
    private var observer: NSObjectProtocol?

    public init(initialState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) {
        self.policy = ThermalPolicy.forState(initialState)
        observer = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.policy = ThermalPolicy.forState(ProcessInfo.processInfo.thermalState)
            }
        }
    }

    public func overrideForTesting(_ state: ProcessInfo.ThermalState) {
        policy = ThermalPolicy.forState(state)
    }

    nonisolated public static func effectivePairCap(userSelectionCount: Int, thermalState: ProcessInfo.ThermalState) -> Int {
        let tierCap = ThermalPolicy.forState(thermalState).maxActivePairs
        return min(max(0, userSelectionCount), tierCap)
    }
}

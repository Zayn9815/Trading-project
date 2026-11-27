import Foundation
import AVFoundation

/// Serialized 4-observer `AVAudioSession` / `AVAudioEngine` lifecycle coordinator.
/// - Deactivates audio session & stops engine in foreground Split-Deck to save battery.
/// - Activates `.playback` + `.moviePlayback` ONLY when arming PiP or playing opt-in earcons.
/// - Handles Interruption (2 retries @ 600ms), ConfigurationChange, RouteChange (CarPlay/headphone mute),
///   and `mediaServicesWereResetNotification`.
@MainActor
public final class AudioLifecycleCoordinator: ObservableObject {
    @Published public private(set) var isSessionActive: Bool = false
    @Published public private(set) var isMutedForRouteChange: Bool = false

    public let engine = AVAudioEngine()
    public let playerNode = AVAudioPlayerNode()
    private var observers: [NSObjectProtocol] = []
    private var isPiPArmed = false

    public init() {
        engine.attach(playerNode)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        registerObservers()
    }

    public func activateForPiP() {
        isPiPArmed = true
        isMutedForRouteChange = false
        activateSessionWithRetries(retriesRemaining: 2)
    }

    public func deactivateForForegroundSplitDeck() {
        isPiPArmed = false
        if playerNode.isPlaying { playerNode.stop() }
        if engine.isRunning { engine.stop() }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        isSessionActive = false
    }

    public func ensureEngineRunningForEarcon() -> Bool {
        guard !isMutedForRouteChange else { return false }
        if !isSessionActive {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                isSessionActive = true
            } catch {
                return false
            }
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                return false
            }
        }
        return true
    }

    private func activateSessionWithRetries(retriesRemaining: Int) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
            if !engine.isRunning {
                try engine.start()
            }
            isSessionActive = true
        } catch {
            isSessionActive = false
            if retriesRemaining > 0 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    self?.activateSessionWithRetries(retriesRemaining: retriesRemaining - 1)
                }
            }
        }
    }

    private func registerObservers() {
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            Task { @MainActor in
                if type == .began {
                    if self.engine.isRunning { self.engine.pause() }
                    self.isSessionActive = false
                } else if type == .ended, self.isPiPArmed {
                    self.activateSessionWithRetries(retriesRemaining: 2)
                }
            }
        })

        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if self.isPiPArmed {
                    self.activateSessionWithRetries(retriesRemaining: 1)
                }
            }
        })

        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let reasonVal = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }
            Task { @MainActor in
                if reason == .oldDeviceUnavailable {
                    self.isMutedForRouteChange = true
                    if self.playerNode.isPlaying { self.playerNode.stop() }
                }
            }
        })

        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.engine.stop()
                self.isSessionActive = false
                if self.isPiPArmed {
                    self.activateSessionWithRetries(retriesRemaining: 2)
                }
            }
        })
    }
}

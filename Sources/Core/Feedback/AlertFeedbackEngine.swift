import Foundation
import CoreHaptics
import AVFoundation
import AudioToolbox

/// Tactile, Voice, and v1.4 In-Memory Synthesized Earcon Feedback Engine.
/// - `CHHapticEngine` signatures: CALL ascending double tap, PUT descending heavy double thud,
///   TOXIC/health 0.25s buzz, ARMING soft single tap (`AudioServicesPlaySystemSound` fallback).
/// - v1.4 Opt-In Ultra-Short Synthesized Earcons (<120ms sine-envelope PCM buffers generated in memory; zero bundled audio assets).
@MainActor
public final class AlertFeedbackEngine: ObservableObject {
    @Published public var earconsEnabled: Bool = false
    @Published public var voiceAlertsEnabled: Bool = false

    private var hapticEngine: CHHapticEngine?
    private let speechSynthesizer = AVSpeechSynthesizer()
    private let audioCoordinator: AudioLifecycleCoordinator

    public init(audioCoordinator: AudioLifecycleCoordinator) {
        self.audioCoordinator = audioCoordinator
    }

    public func prepareHaptics() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        if hapticEngine == nil {
            hapticEngine = try? CHHapticEngine()
            hapticEngine?.resetHandler = { [weak self] in
                Task { @MainActor in try? self?.hapticEngine?.start() }
            }
        }
        try? hapticEngine?.start()
    }

    public func playCallConfirmed(symbol: String) {
        playHapticPattern([
            (time: 0.0, intensity: 0.7, sharpness: 0.6, duration: 0.06),
            (time: 0.12, intensity: 1.0, sharpness: 0.95, duration: 0.08)
        ], fallbackSystemSound: 1519)
        if earconsEnabled { playSynthesizedEarcon(frequencies: [880.0, 1320.0], durationMs: 110.0) }
        if voiceAlertsEnabled { speak("Call \(symbol)") }
    }

    public func playPutConfirmed(symbol: String) {
        playHapticPattern([
            (time: 0.0, intensity: 1.0, sharpness: 0.35, duration: 0.08),
            (time: 0.14, intensity: 0.6, sharpness: 0.20, duration: 0.09)
        ], fallbackSystemSound: 1520)
        if earconsEnabled { playSynthesizedEarcon(frequencies: [360.0, 240.0], durationMs: 115.0) }
        if voiceAlertsEnabled { speak("Put \(symbol)") }
    }

    public func playArmingCue() {
        playHapticPattern([
            (time: 0.0, intensity: 0.4, sharpness: 0.3, duration: 0.05)
        ], fallbackSystemSound: 1519)
    }

    public func playToxicOrHealthBuzz() {
        playHapticPattern([
            (time: 0.0, intensity: 0.5, sharpness: 0.8, duration: 0.25)
        ], fallbackSystemSound: 1521)
    }

    public func playMissedEntryCancelTick() {
        playHapticPattern([
            (time: 0.0, intensity: 0.45, sharpness: 0.75, duration: 0.04),
            (time: 0.07, intensity: 0.45, sharpness: 0.75, duration: 0.04)
        ], fallbackSystemSound: 1521)
        if earconsEnabled { playSynthesizedEarcon(frequencies: [520.0, 420.0], durationMs: 85.0) }
    }

    private func playHapticPattern(
        _ specs: [(time: Double, intensity: Float, sharpness: Float, duration: Double)],
        fallbackSystemSound: SystemSoundID
    ) {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else {
            AudioServicesPlaySystemSound(fallbackSystemSound)
            return
        }
        prepareHaptics()
        guard let engine = hapticEngine else {
            AudioServicesPlaySystemSound(fallbackSystemSound)
            return
        }
        let events = specs.map { spec in
            CHHapticEvent(
                eventType: spec.duration > 0.1 ? .hapticContinuous : .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: spec.intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: spec.sharpness)
                ],
                relativeTime: spec.time,
                duration: spec.duration
            )
        }
        if let pattern = try? CHHapticPattern(events: events, parameters: []),
           let player = try? engine.makePlayer(with: pattern) {
            try? player.start(atTime: CHHapticTimeImmediate)
        } else {
            AudioServicesPlaySystemSound(fallbackSystemSound)
        }
    }

    /// Generates a clean sub-120ms sine-envelope PCM buffer in memory (zero bundled `.mp3`/`.wav` assets).
    private func playSynthesizedEarcon(frequencies: [Double], durationMs: Double) {
        guard audioCoordinator.ensureEngineRunningForEarcon() else { return }
        let sampleRate: Double = 44_100
        let totalFrames = AVAudioFrameCount(sampleRate * (min(durationMs, 120.0) / 1000.0))
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames),
              let channelData = buffer.floatChannelData?[0] else { return }

        buffer.frameLength = totalFrames
        let segFrames = max(1, Int(totalFrames) / max(1, frequencies.count))

        for i in 0..<Int(totalFrames) {
            let segIdx = min(frequencies.count - 1, i / segFrames)
            let freq = frequencies[segIdx]
            let t = Double(i) / sampleRate
            let norm = Double(i) / Double(max(1, Int(totalFrames) - 1))
            // Smooth Hann-like attack/release envelope
            let env = sin(Double.pi * norm)
            channelData[i] = Float(0.22 * env * sin(2.0 * Double.pi * freq * t))
        }

        let node = audioCoordinator.playerNode
        node.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        if !node.isPlaying { node.play() }
    }

    private func speak(_ phrase: String) {
        let utterance = AVSpeechUtterance(string: phrase)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        speechSynthesizer.speak(utterance)
    }
}

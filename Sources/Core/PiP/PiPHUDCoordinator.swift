import Foundation
import AVKit
import AVFoundation
import CoreMedia
import CoreVideo
import UIKit

/// App-lifetime `@MainActor` Picture-in-Picture HUD coordinator.
/// - Holds `AVSampleBufferDisplayLayer`, `AVPictureInPictureController`, and `ContentSource` strongly for app lifetime.
/// - Uses 480x270 IOSurface-backed `CVPixelBufferPool` with `kCMSampleAttachmentKey_DisplayImmediately`.
/// - 0 Hz idle (+20s heartbeat) / 1 Hz countdown; halts cleanly on thermal `.critical`.
@MainActor
public final class PiPHUDCoordinator: NSObject, ObservableObject, PiPHUDCoordinating, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    @Published public private(set) var isPiPActive: Bool = false
    @Published public private(set) var isPiPPossible: Bool = false

    public let displayLayer: AVSampleBufferDisplayLayer
    private var pipController: AVPictureInPictureController?
    private var contentSource: AVPictureInPictureController.ContentSource?
    private var pixelBufferPool: CVPixelBufferPool?
    private var lastModel: HUDRenderModel?
    private var thermalState: ProcessInfo.ThermalState = .nominal
    private var heartbeatTimer: Timer?
    private var lastRenderMonotonic: Double = 0

    public override init() {
        self.displayLayer = AVSampleBufferDisplayLayer()
        super.init()
        configureDisplayLayer()
        createPixelBufferPool()
        setupPiPController()
    }

    private func configureDisplayLayer() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.frame = CGRect(x: 0, y: 0, width: HUDGraphicsRenderer.width, height: HUDGraphicsRenderer.height)
    }

    private func createPixelBufferPool() {
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 3
        ]
        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: HUDGraphicsRenderer.width,
            kCVPixelBufferHeightKey as String: HUDGraphicsRenderer.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &pixelBufferPool)
    }

    private func setupPiPController() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        self.contentSource = source
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        // Guarded KVC for minimal controls style
        if controller.responds(to: NSSelectorFromString("setControlsStyle:")) {
            controller.setValue(1, forKey: "controlsStyle")
        }
        self.pipController = controller
        self.isPiPPossible = controller.isPictureInPicturePossible
    }

    public func startPiPIfReady() {
        guard thermalState != .critical else { return }
        if let model = lastModel {
            enqueueFrame(for: model)
        }
        if let controller = pipController, !controller.isPictureInPictureActive {
            controller.startPictureInPicture()
        }
        startHeartbeatTimer()
    }

    public func stopPiPWithoutDestroyingLayer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        if let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
    }

    public func updateModel(_ model: HUDRenderModel) {
        let changed = (model != lastModel)
        lastModel = model
        guard thermalState != .critical else { return }

        let now = ServerClockSync.currentMonotonicSeconds()
        let minInterval: Double = (thermalState == .serious) ? 20.0 : 0.95
        if changed && (now - lastRenderMonotonic >= minInterval || isCriticalTransition(model.armingState)) {
            enqueueFrame(for: model)
            lastRenderMonotonic = now
        }
    }

    public func applyThermalTier(_ state: ProcessInfo.ThermalState) {
        thermalState = state
        if state == .critical {
            stopPiPWithoutDestroyingLayer()
        }
    }

    private func isCriticalTransition(_ arming: ArmingState) -> Bool {
        switch arming {
        case .confirmed, .aborted: return true
        default: return false
        }
    }

    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 20.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPiPActive, let model = self.lastModel, self.thermalState != .critical else { return }
                self.enqueueFrame(for: model)
            }
        }
    }

    private func enqueueFrame(for model: HUDRenderModel) {
        guard let pool = pixelBufferPool else { return }
        var bufferOut: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &bufferOut)
        guard status == kCVReturnSuccess, let pixelBuffer = bufferOut else { return }

        HUDGraphicsRenderer.render(model: model, into: pixelBuffer)

        var formatDesc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard let desc = formatDesc else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard let sb = sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sb)
    }

    // MARK: - AVPictureInPictureControllerDelegate
    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.isPiPActive = true }
    }

    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.isPiPActive = false }
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate
    nonisolated public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated public func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated public func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

import AVFAudio
import CoreMedia
import Foundation
import UIKit

/// Phase-locked to capture PTS, independent of callback scheduling jitter.
struct CaptureFramePacer {
    private var nextPTS: Double?
    private var lastPTS: Double?
    private let interval = 1.0 / 60.0

    mutating func shouldEncode(_ pts: Double) -> Bool {
        guard pts.isFinite else { return false }
        if nextPTS == nil || (lastPTS != nil && pts < lastPTS!) {
            lastPTS = pts
            nextPTS = pts + interval
            return true
        }
        if pts == lastPTS { return false }
        lastPTS = pts
        guard pts + 0.0005 >= nextPTS! else { return false }
        let steps = max(1.0, ((pts + 0.0005 - nextPTS!) / interval).rounded(.down) + 1.0)
        nextPTS! += steps * interval
        return true
    }
}

#if canImport(ScreenCaptureKit)
import ScreenCaptureKit

/// Aspect-preserving 1080p-class capture for iOS 27+.
///
/// ScreenCaptureKit runs inside this app rather than the broadcast extension.
/// Request a 1080-pixel short side and retain the screen's aspect ratio.
///
/// Encoded video/audio still goes through the same `ScreenStreamer` ring
/// buffers and TCP servers the broadcast extension uses, so the desktop app
/// and relay keep working unchanged.
///
/// This path is compiled only when the build SDK contains ScreenCaptureKit
/// for iOS (Xcode 27+). Older SDKs skip it entirely and the broadcast
/// extension remains the only capture path.
@available(iOS 27.0, *)
@MainActor
final class ScreenCaptureController: NSObject, ObservableObject {
    static let shared = ScreenCaptureController()

    private let fps = 60
    private static let bitRate = 110_000_000

    @Published private(set) var isRunning = false
    @Published private(set) var status = "Idle"
    @Published private(set) var lastError: String?

    private var stream: SCStream?
    private var streamer: ScreenStreamer?
    private var sink: ScreenCaptureFrameSink?
    private var pendingConfiguration: SCStreamConfiguration?
    private var savedFilter: SCContentFilter?
    private var watchdog: Task<Void, Never>?
    private var recoveryAttempts = 0

    private override init() {
        super.init()
        SCContentSharingPicker.shared.add(self)
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        lastError = nil
        status = "Choose the full display in the picker..."

        pendingConfiguration = makeConfiguration()

        var orientation = "unknown"
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            orientation = "\(scene.interfaceOrientation.rawValue)"
        }
        diag("start requested orientation=\(orientation) preset=1080p60")

        let picker = SCContentSharingPicker.shared
        var pickerConfiguration = SCContentSharingPickerConfiguration()
        pickerConfiguration.showsMicrophoneControl = false
        pickerConfiguration.showsCameraControl = false
        picker.defaultConfiguration = pickerConfiguration
        picker.isActive = true
        picker.present()
    }

    func stop() {
        Task { await stopCapture() }
    }

    private func startStream(filter: SCContentFilter, configuration: SCStreamConfiguration) async {
        // Keep an audio session alive: ScreenCaptureKit's audio output needs the
        // app's audio session active, otherwise it delivers silent buffers.
        activateAudioSession()

        // Re-derive the size from the filter: the person may have started the
        // picker in portrait and rotated before choosing the display.
        var configuration = configuration
        let size = Self.outputSize()
        configuration.width = size.width
        configuration.height = size.height

        do {
            let streamer = ScreenStreamer()
            try streamer.start(StreamerConfig(
                port: 12005,
                rect: CGRect.zero,
                scaleFactor: Self.scaleFactor,
                qualityFactor: 0.5,
                expectedFrameRate: self.fps,
                averageBitRate: Self.bitRate,
                isRealTime: true,
                audioPort: 12006,
                audioBitRate: 128_000
            ))

            let sink = ScreenCaptureFrameSink(
                streamer: streamer,
                context: CIContext(options: [.cacheIntermediates: false])
            )

            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.videoQueue)
            try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.audioQueue)
            try await stream.startCapture()

            self.stream = stream
            self.streamer = streamer
            self.sink = sink
            self.savedFilter = filter
            self.recoveryAttempts = 0
            isRunning = true
            status = "Capturing 1080p - automatic orientation - target \(fps) fps"
            diag("started \(size.width)x\(size.height) target=\(fps)fps \(Self.bitRate)bps")
            startWatchdog()
        } catch {
            teardown()
            lastError = error.localizedDescription
            status = "Failed: \(error.localizedDescription)"
            diag("start failed: \(error.localizedDescription)")
        }
    }

    /// A stream can go silent without reporting an error (backgrounded too
    /// early, display asleep, occluded content). Rebuild it from the same
    /// filter so the PC side simply resumes, at most a few times.
    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.isRunning, let sink = self.sink else { continue }

                let bytes = self.streamer?.videoBytesWritten ?? 0
                let counts = sink.frameCounts
                let encoded = self.streamer?.encodedFrameCount ?? 0
                diag("hb received=\(counts.received) submitted=\(counts.submitted) encoded=\(encoded) ring=\(bytes) silence=\(Int(sink.secondsSinceLastFrame)) tries=\(self.recoveryAttempts)")

                let silence = sink.secondsSinceLastFrame
                if silence < 2 {
                    self.recoveryAttempts = 0
                    continue
                }
                guard silence > 5, let filter = self.savedFilter else { continue }

                if self.recoveryAttempts >= 3 {
                    self.status = "No frames — check the screen is on and unlocked"
                    continue
                }
                self.recoveryAttempts += 1
                self.status = "No frames — restarting capture (\(self.recoveryAttempts)/3)…"
                diag("watchdog: \(Int(silence))s silence, restarting")
                await self.restartCapture(filter: filter)
            }
        }
    }

    private func restartCapture(filter: SCContentFilter) async {
        if let stream {
            try? await stream.stopCapture()
        }
        teardown()
        await startStream(filter: filter, configuration: makeConfiguration())
    }

    private func stopCapture() async {
        if let stream {
            try? await stream.stopCapture()
        }
        teardown()
        SCContentSharingPicker.shared.isActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = "Stopped"
    }

    private func activateAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
            diag("audio session active")
        } catch {
            diag("audio session failed: \(error.localizedDescription)")
        }
    }

    private func teardown() {
        watchdog?.cancel()
        watchdog = nil
        sink = nil
        stream = nil
        streamer?.stop()
        streamer = nil
        isRunning = false
    }

    // MARK: - Configuration

    /// Request the native portrait raster; orient pixels using each frame's metadata.
    /// Requesting a landscape canvas here pillarboxed the portrait raster on-device.
    private static func outputSize() -> (width: Int, height: Int) {
        let native = UIScreen.main.nativeBounds.size
        let nativeLong = Double(max(native.width, native.height))
        let nativeShort = Double(min(native.width, native.height))
        let shortSide = 1080
        let longSide = Int((Double(shortSide) * nativeLong / nativeShort / 2.0).rounded()) * 2

        return (shortSide, longSide)
    }

    /// Scale native pixels so the encoded short side is 1080. iOS delivers
    /// frames at native resolution regardless of SCStreamConfiguration
    /// width/height, so the downscale must happen at the encoder.
    private static var scaleFactor: Float {
        let native = UIScreen.main.nativeBounds.size
        let nativeShort = Double(min(native.width, native.height))
        return Float(1080.0 / nativeShort)
    }

    private func makeConfiguration() -> SCStreamConfiguration {
        let size = Self.outputSize()

        // iOS exposes only width/height + audio on SCStreamConfiguration.
        // Frame interval and pixel format cannot be configured here (they are
        // macOS-only). The sink limits delivery to the 60 fps target; actual
        // capture rate remains dependent on the system and workload.
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height

        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = false
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        return configuration
    }
}

// MARK: - Picker

@available(iOS 27.0, *)
extension ScreenCaptureController: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didUpdateWith filter: SCContentFilter,
        for stream: SCStream?
    ) {
        Task { @MainActor in
            guard let configuration = self.pendingConfiguration else { return }
            self.pendingConfiguration = nil
            diag("picker didUpdate: filter received, starting stream")
            await self.startStream(filter: filter, configuration: configuration)
        }
    }

    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didCancelFor stream: SCStream?
    ) {
        Task { @MainActor in
            self.pendingConfiguration = nil
            if !self.isRunning {
                self.status = "Picker cancelled"
            }
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            self.lastError = error.localizedDescription
            self.status = "Failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Stream delegate

@available(iOS 27.0, *)
extension ScreenCaptureController: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        diag("stream stopped with error: \(error.localizedDescription)")
        Task { @MainActor in
            self.lastError = error.localizedDescription
            self.status = "Stopped: \(error.localizedDescription)"
            self.teardown()
        }
    }
}

/// Runs on the stream's sample queues, never on the main actor: at 60 fps a
/// per-frame hop to MainActor would allocate a Task per frame and could
/// reorder frames. ScreenCaptureKit calls each output queue serially.
@available(iOS 27.0, *)
final class ScreenCaptureFrameSink: NSObject, SCStreamOutput, @unchecked Sendable {
    let videoQueue = DispatchQueue(label: "screencapture.video", qos: .userInitiated)
    let audioQueue = DispatchQueue(label: "screencapture.audio", qos: .userInitiated)

    private let streamer: ScreenStreamer
    private let context: CIContext

    private let stateLock = NSLock()
    private var lastFrameAt: CFTimeInterval = CACurrentMediaTime()
    private var pacer = CaptureFramePacer()
    private var receivedFrames = 0
    private var submittedFrames = 0
    private var lastOrientation: CGImagePropertyOrientation?

    private var didLogFirstFrame = false
    private var didLogOrientation = false

    init(streamer: ScreenStreamer, context: CIContext) {
        self.streamer = streamer
        self.context = context
    }

    var secondsSinceLastFrame: CFTimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        return CACurrentMediaTime() - lastFrameAt
    }

    var frameCounts: (received: Int, submitted: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (receivedFrames, submittedFrames)
    }

    // MARK: - Frame attachment reading
    //
    // CMSampleBufferGetSampleAttachmentsArray returns CFDictionaries whose keys
    // are CFStrings (the SCStreamFrameInfo raw values). A bridging cast to
    // [[SCStreamFrameInfo: Any]] yields nil, so read through [String: Any].

    private static func firstAttachment(_ raw: CFArray?) -> [String: Any]? {
        (raw as? [[String: Any]])?.first
    }

    private static func rawStatus(_ raw: CFArray?) -> Int? {
        guard let dict = firstAttachment(raw), let value = dict[SCStreamFrameInfo.status.rawValue] else { return nil }
        return (value as? NSNumber)?.intValue ?? (value as? Int)
    }

    private static func rawOrientation(_ raw: CFArray?) -> UInt32? {
        guard let dict = firstAttachment(raw), let value = dict[SCStreamFrameInfo.videoOrientation.rawValue] else { return nil }
        if let n = value as? NSNumber { return n.uint32Value }
        if let n = value as? UInt32 { return n }
        if let n = value as? Int { return UInt32(n) }
        if let n = value as? UInt64 { return UInt32(n) }
        return nil
    }

    private static func deviceOrientation() -> CGImagePropertyOrientation? {
        switch UIDevice.current.orientation {
        case .landscapeLeft: return .left
        case .landscapeRight: return .right
        case .portrait: return .up
        case .portraitUpsideDown: return .down
        case .faceUp, .faceDown, .unknown: return nil
        @unknown default: return nil
        }
    }

    private static func attachmentDescription(_ raw: CFArray?) -> String {
        guard let dict = firstAttachment(raw) else { return String(describing: raw) }
        return dict.keys.sorted().joined(separator: ",")
    }

    nonisolated func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard sampleBuffer.isValid else { return }

        switch type {
        case .screen:
            encodeScreen(sampleBuffer)
        case .audio:
            streamer.encodeAudio(sampleBuffer: sampleBuffer)
        default:
            break
        }
    }

    private func encodeScreen(_ sampleBuffer: CMSampleBuffer) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false
        )
        // Skip frames the system marks idle/incomplete (occluded, resize).
        if let rawStatus = Self.rawStatus(attachments),
           let frameStatus = SCFrameStatus(rawValue: rawStatus),
           frameStatus != .complete {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric else { return }
        stateLock.lock()
        lastFrameAt = CACurrentMediaTime()
        receivedFrames += 1
        guard pacer.shouldEncode(CMTimeGetSeconds(pts)) else {
            stateLock.unlock()
            return
        }

        // iOS 27 supplies EXIF/CGImagePropertyOrientation on each frame via the
        // videoOrientation attachment. Preserve the last known value if a frame
        // omits it; fall back to the physical device orientation, never the
        // recorder app's UI orientation while a different app is foreground.
        //
        // .videoOrientation can report .up (the buffer's canonical portrait
        // orientation) even when the display is landscape, which would leave the
        // output portrait. So only trust a non-.up value; otherwise use the
        // physical device orientation.
        let reported = Self.rawOrientation(attachments).flatMap { CGImagePropertyOrientation(rawValue: $0) }
        let device = Self.deviceOrientation()
        if reported == nil && !didLogOrientation {
            didLogOrientation = true
            diag("no videoOrientation metadata; device=\(device?.rawValue ?? 0); attachments=\(Self.attachmentDescription(attachments))")
        }
        let orientation: CGImagePropertyOrientation
        if let reported, reported != .up {
            orientation = reported
        } else if let device {
            orientation = device
        } else {
            orientation = lastOrientation ?? .up
        }
        let changedOrientation = orientation != lastOrientation
        lastOrientation = orientation
        submittedFrames += 1
        stateLock.unlock()
        if changedOrientation {
            diag("capture orientation=\(orientation.rawValue) metadata=\(reported != nil)")
        }
        if !didLogFirstFrame, let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            didLogFirstFrame = true
            diag("first frame \(CVPixelBufferGetWidth(imageBuffer))x\(CVPixelBufferGetHeight(imageBuffer))")
        }

        streamer.encode(
            sampleBuffer: sampleBuffer,
            context: context,
            orientation: orientation,
            useReportedOrientation: true
        )
    }
}

#endif

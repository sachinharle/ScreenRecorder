import AVFoundation
import ScreenCaptureKit

public struct RecordingOptions: Sendable {
    public var systemAudio = true
    public var microphone = true
    /// Capture device ID; nil uses the system default input.
    public var microphoneID: String?
    public var fps = 60
    public var showsCursor = true
    public init() {}
}

public struct AudioLevels: Sendable, Equatable {
    public var system: Float = 0
    public var microphone: Float = 0
    public init() {}
}

/// One recording, from start to saved file. Create a new instance for each recording.
public final class ScreenRecording: NSObject, @unchecked Sendable {
    /// Called on a background queue if capture ends by itself, e.g. the display is unplugged,
    /// the user stops sharing from the menu bar, or the disk fills up. Call `stop()` to save.
    public var onInterruption: (@Sendable (Error) -> Void)?

    private let queue = DispatchQueue(label: "screen-recording", qos: .userInitiated)
    private let destination: URL
    private let rawURL: URL
    private let writer: MovieWriter
    private var stream: SCStream!
    private var levels = AudioLevels()
    private var stopped = false
    private var reportedInterruption = false

    /// - Parameter destination: the final `.mp4` URL. While recording, a `.mov` sits next to it.
    public init(filter: SCContentFilter, options: RecordingOptions, destination: URL) throws {
        self.destination = destination
        rawURL = destination.deletingPathExtension().appendingPathExtension("recording.mov")

        let scale = CGFloat(filter.pointPixelScale)
        let width = Self.even(filter.contentRect.width * scale)
        let height = Self.even(filter.contentRect.height * scale)

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.itur_709
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.queueDepth = 8
        config.showsCursor = options.showsCursor
        config.capturesAudio = options.systemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.captureMicrophone = options.microphone
        config.microphoneCaptureDeviceID = options.microphoneID

        var audio: [MovieWriter.AudioSource] = []
        if options.systemAudio { audio.append(.system) }
        if options.microphone { audio.append(.microphone) }
        writer = try MovieWriter(url: rawURL, width: width, height: height, fps: options.fps, audio: audio)
        super.init()

        stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if options.systemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        if options.microphone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        }
    }

    public func start() async throws {
        do {
            try await stream.startCapture()
        } catch {
            try? FileManager.default.removeItem(at: rawURL)
            throw error
        }
    }

    public func pause() { queue.async { self.writer.pause(at: Self.now) } }
    public func resume() { queue.async { self.writer.resume(at: Self.now) } }

    /// Peak levels since the previous call.
    public func takeLevels() -> AudioLevels {
        queue.sync {
            defer { levels = AudioLevels() }
            return levels
        }
    }

    /// Stops capture and returns the URL of the saved file.
    public func stop() async throws -> URL {
        let end = Self.now
        try? await stream.stopCapture()   // Throws if the stream already ended by itself.
        queue.sync { stopped = true }     // From here on, no callback touches the writer.
        do {
            try await writer.finish(at: end)
        } catch RecorderError.noFrames {
            try? FileManager.default.removeItem(at: rawURL)
            throw RecorderError.noFrames
        }
        do {
            try await MovieFinalizer.finalize(rawURL, to: destination)
        } catch {
            return rawURL   // The raw recording is complete and playable, so keep it.
        }
        try? FileManager.default.removeItem(at: rawURL)
        return destination
    }

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    private static func even(_ value: CGFloat) -> Int { max(2, Int(value.rounded()) / 2 * 2) }

    private func interrupt(_ error: Error) {
        guard !stopped, !reportedInterruption else { return }
        reportedInterruption = true
        onInterruption?(error)
    }
}

extension ScreenRecording: SCStreamOutput, SCStreamDelegate {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, sample.isValid else { return }
        switch type {
        case .screen:
            guard sample.isCompleteFrame, let frame = sample.imageBuffer else { return }
            writer.appendVideo(frame, at: sample.presentationTimeStamp)
        case .audio:
            levels.system = max(levels.system, sample.peakLevel)
            writer.appendAudio(sample, from: .system)
        case .microphone:
            levels.microphone = max(levels.microphone, sample.peakLevel)
            if let mono = sample.downmixedIfNeeded() { writer.appendAudio(mono, from: .microphone) }
        @unknown default:
            break
        }
        if writer.hasFailed { interrupt(writer.failure) }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { self.interrupt(error) }
    }
}

private extension CMSampleBuffer {
    /// ScreenCaptureKit also sends idle and blank notices that carry no new picture.
    var isCompleteFrame: Bool {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]]
        guard let raw = attachments?.first?[.status] as? Int else { return false }
        return SCFrameStatus(rawValue: raw) == .complete
    }
}

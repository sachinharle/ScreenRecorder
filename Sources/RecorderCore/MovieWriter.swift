import AVFoundation

public enum RecorderError: LocalizedError {
    case noFrames
    case sourceUnavailable
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noFrames: "No video frames were captured, so nothing was saved."
        case .sourceUnavailable: "The selected screen or window is no longer available."
        case .writeFailed(let reason): "The recording could not be written: \(reason)"
        }
    }
}

/// Writes captured samples to a QuickTime file, with system audio and microphone on separate tracks.
///
/// Not thread-safe: call every method from one serial queue. All times are host-clock times.
final class MovieWriter {
    enum AudioSource { case system, microphone }

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private var audioInputs: [AudioSource: AVAssetWriterInput] = [:]

    private var sessionStarted = false
    private var latestFrame: CVPixelBuffer?
    private var lastVideoTime = CMTime.invalid

    // Paused stretches are cut out by shifting later samples back by `pausedTotal`.
    private var pausedAt: CMTime?
    private var resumedAt = CMTime.negativeInfinity
    private var pausedTotal = CMTime.zero

    init(url: URL, width: Int, height: Int, fps: Int, audio: [AudioSource]) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Fragments keep the file playable if the app or the Mac dies mid-recording.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        // H.264 plays everywhere, but hardware encoding stops around 4K.
        let useHEVC = width > 4096 || height > 2304
        let bitrate = min(Int(Double(width * height * fps) * 0.08), 50_000_000)
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: useHEVC ? AVVideoCodecType.hevc : .h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ])
        videoInput.expectsMediaDataInRealTime = true
        pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput)
        writer.add(videoInput)

        for source in audio {
            let channels = source == .system ? 2 : 1
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: 128_000 * channels,
            ])
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            audioInputs[source] = input
        }

        guard writer.startWriting() else { throw failure }
    }

    var failure: RecorderError {
        .writeFailed(writer.error?.localizedDescription ?? "unknown error")
    }
    var hasFailed: Bool { writer.status == .failed }

    func appendVideo(_ frame: CVPixelBuffer, at time: CMTime) {
        latestFrame = frame   // Kept even while paused, so resuming shows the current screen.
        guard let time = movieTime(for: time) else { return }
        if !sessionStarted {
            writer.startSession(atSourceTime: time)
            sessionStarted = true
        }
        writeFrame(frame, at: time)
    }

    func appendAudio(_ sample: CMSampleBuffer, from source: AudioSource) {
        guard sessionStarted, let input = audioInputs[source], input.isReadyForMoreMediaData,
              let time = movieTime(for: sample.presentationTimeStamp, duration: sample.duration)
        else { return }
        guard let shifted = try? CMSampleBuffer(copying: sample, withNewTiming: [
            CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: sampleRate(of: sample)),
                presentationTimeStamp: time,
                decodeTimeStamp: .invalid)
        ]) else { return }
        input.append(shifted)
    }

    func pause(at time: CMTime) {
        if pausedAt == nil { pausedAt = time }
    }

    func resume(at time: CMTime) {
        guard let start = pausedAt else { return }
        pausedTotal = pausedTotal + (time - start)
        pausedAt = nil
        resumedAt = time
        if sessionStarted, let latestFrame { writeFrame(latestFrame, at: time - pausedTotal) }
    }

    func finish(at time: CMTime) async throws {
        guard sessionStarted, let latestFrame else {
            writer.cancelWriting()
            throw RecorderError.noFrames
        }
        guard !hasFailed else { throw failure }
        // A still screen sends no new frames, so repeat the last one to hold the picture to the end.
        let end = (pausedAt ?? time) - pausedTotal
        writeFrame(latestFrame, at: end)
        writer.endSession(atSourceTime: end + CMTime(value: 1, timescale: 60))
        videoInput.markAsFinished()
        audioInputs.values.forEach { $0.markAsFinished() }
        await writer.finishWriting()
        guard writer.status == .completed else { throw failure }
    }

    private func writeFrame(_ frame: CVPixelBuffer, at time: CMTime) {
        guard videoInput.isReadyForMoreMediaData,
              !lastVideoTime.isValid || time > lastVideoTime else { return }
        if pixelAdaptor.append(frame, withPresentationTime: time) { lastVideoTime = time }
    }

    /// Converts a capture time to a movie time, or returns nil if it falls in a paused stretch.
    private func movieTime(for time: CMTime, duration: CMTime = .zero) -> CMTime? {
        if let pausedAt, time + duration > pausedAt { return nil }
        if time < resumedAt { return nil }
        return time - pausedTotal
    }

    private func sampleRate(of sample: CMSampleBuffer) -> CMTimeScale {
        let rate = sample.formatDescription?.audioStreamBasicDescription?.mSampleRate ?? 48_000
        return CMTimeScale(rate)
    }
}

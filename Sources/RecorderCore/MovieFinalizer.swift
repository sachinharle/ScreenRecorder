import AVFoundation

/// Turns the raw recording into an MP4: video is copied untouched, and all audio tracks are mixed
/// into one, because most players and websites only play the first audio track.
enum MovieFinalizer {
    static func finalize(_ source: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecorderError.noFrames
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let videoFormat = try await videoTrack.load(.formatDescriptions).first

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        var pumps: [Pump] = []
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        pumps.append(Pump(output: videoOutput, input: videoInput, label: "video"))

        if !audioTracks.isEmpty {
            let mix = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false,
            ])
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            pumps.append(Pump(output: mix, input: audioInput, label: "audio"))
        }
        for pump in pumps {
            pump.input.expectsMediaDataInRealTime = false
            reader.add(pump.output)
            writer.add(pump.input)
        }

        do {
            guard writer.startWriting() else { throw error(writer.error) }
            guard reader.startReading() else { throw error(reader.error) }
            writer.startSession(atSourceTime: .zero)
            await withTaskGroup(of: Void.self) { group in
                for pump in pumps { group.addTask { await pump.run() } }
            }
            guard reader.status == .completed else { throw error(reader.error ?? writer.error) }
            writer.endSession(atSourceTime: duration)
            await writer.finishWriting()
            guard writer.status == .completed else { throw error(writer.error) }
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private static func error(_ underlying: Error?) -> RecorderError {
        .writeFailed(underlying?.localizedDescription ?? "unknown error")
    }

    /// Moves samples from one reader output to one writer input until the track ends.
    private final class Pump: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        private let queue: DispatchQueue

        init(output: AVAssetReaderOutput, input: AVAssetWriterInput, label: String) {
            self.output = output
            self.input = input
            output.alwaysCopiesSampleData = false
            queue = DispatchQueue(label: "finalizer.\(label)")
        }

        func run() async {
            await withCheckedContinuation { continuation in
                var finished = false
                input.requestMediaDataWhenReady(on: queue) { [self] in
                    guard !finished else { return }
                    while input.isReadyForMoreMediaData {
                        if let sample = output.copyNextSampleBuffer(), input.append(sample) { continue }
                        finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                }
            }
        }
    }
}

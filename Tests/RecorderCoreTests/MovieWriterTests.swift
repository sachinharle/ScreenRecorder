import AVFoundation
import XCTest
@testable import RecorderCore

/// Feeds synthetic frames and tones through the writer and finalizer, then inspects the MP4.
final class MovieWriterTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testMixesBothSourcesIntoOneTrack() async throws {
        let movie = try await record(seconds: 3, audio: [.system, .microphone])
        let audio = try await movie.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1)
        let duration = try await movie.load(.duration).seconds
        XCTAssertEqual(duration, 3, accuracy: 0.1)
        let samples = try await decode(movie)
        XCTAssertGreaterThan(amplitude(of: 440, in: samples), 0.1, "system audio missing")
        XCTAssertGreaterThan(amplitude(of: 1000, in: samples), 0.1, "microphone missing")
        XCTAssertLessThan(amplitude(of: 2500, in: samples), 0.01)
    }

    func testPauseIsCutOut() async throws {
        let movie = try await record(seconds: 4, audio: [.system, .microphone], pause: 1.0..<3.0)
        let duration = try await movie.load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.1)
        let samples = try await decode(movie)
        XCTAssertEqual(Double(samples.count) / 48_000, 2, accuracy: 0.1)
        XCTAssertGreaterThan(amplitude(of: 440, in: Array(samples.suffix(24_000))), 0.1)
    }

    func testStillScreenKeepsFullLength() async throws {
        let movie = try await record(seconds: 3, audio: [], frameCount: 1)
        let track = try await movie.loadTracks(withMediaType: .video)[0]
        let length = try await track.load(.timeRange).duration.seconds
        XCTAssertEqual(length, 3, accuracy: 0.1)
        let audio = try await movie.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty)
    }

    func testMultichannelMicrophoneIsDownmixed() throws {
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 8)!
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        buffer.frameLength = 480
        for c in 0..<8 { for i in 0..<480 { buffer.floatChannelData![c][i] = c == 2 ? 0.5 : 0 } }
        let mono = try XCTUnwrap(buffer.sampleBuffer(at: .zero)?.downmixedIfNeeded())
        XCTAssertEqual(mono.formatDescription?.audioStreamBasicDescription?.mChannelsPerFrame, 1)
        XCTAssertEqual(mono.numSamples, 480)
        XCTAssertEqual(mono.peakLevel, 0.5, accuracy: 0.001)
    }

    func testNoFramesThrows() async throws {
        let writer = try MovieWriter(
            url: folder.appendingPathComponent("e.mov"), width: 320, height: 240, fps: 30, audio: [])
        do {
            try await writer.finish(at: .zero)
            XCTFail("expected an error")
        } catch RecorderError.noFrames {}
    }

    // MARK: - Helpers

    private func record(
        seconds: Double, audio: [MovieWriter.AudioSource], frameCount: Int = .max, pause: Range<Double>? = nil
    ) async throws -> AVURLAsset {
        let raw = folder.appendingPathComponent("raw.mov"), out = folder.appendingPathComponent("out.mp4")
        let writer = try MovieWriter(url: raw, width: 320, height: 240, fps: 50, audio: audio)
        let start = 1000.0   // Host-clock times are large, not zero-based.
        func time(_ s: Double) -> CMTime { CMTime(seconds: start + s, preferredTimescale: 48_000) }
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)

        for i in 0..<Int(seconds * 50) {
            let t = Double(i) / 50
            if let pause, i == Int(pause.lowerBound * 50) { writer.pause(at: time(t)) }
            if let pause, i == Int(pause.upperBound * 50) { writer.resume(at: time(t)) }
            if i < frameCount { writer.appendVideo(pixels!, at: time(t)) }
            // The microphone runs at a different rate, as Bluetooth headsets do.
            if audio.contains(.system) {
                writer.appendAudio(tone(440, rate: 48_000, channels: 2, from: t, at: time(t)), from: .system)
            }
            if audio.contains(.microphone) {
                writer.appendAudio(tone(1000, rate: 24_000, channels: 1, from: t, at: time(t)), from: .microphone)
            }
            try await Task.sleep(for: .milliseconds(4))   // Let the real-time encoder keep up.
        }
        try await writer.finish(at: time(seconds))
        try await MovieFinalizer.finalize(raw, to: out)
        return AVURLAsset(url: out)
    }

    private func tone(_ hz: Double, rate: Double, channels: UInt32, from t: Double, at time: CMTime) -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        let frames = Int(rate / 50)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames))!
        buffer.frameLength = UInt32(frames)
        for c in 0..<Int(channels) {
            for i in 0..<frames {
                buffer.floatChannelData![c][i] = Float(0.3 * sin(2 * .pi * hz * (t + Double(i) / rate)))
            }
        }
        return buffer.sampleBuffer(at: time)!
    }

    /// First channel at 48 kHz.
    private func decode(_ asset: AVAsset) async throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: 48_000,
        ])
        reader.add(output)
        reader.startReading()
        var samples: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            try sample.withAudioBufferList { list, _ in
                samples.append(contentsOf: UnsafeBufferPointer<Float>(list[0]))
            }
        }
        return samples
    }

    private func amplitude(of hz: Double, in samples: [Float]) -> Double {
        var re = 0.0, im = 0.0
        for (i, s) in samples.enumerated() {
            let a = 2 * .pi * hz * Double(i) / 48_000
            re += Double(s) * cos(a)
            im += Double(s) * sin(a)
        }
        return 2 * (re * re + im * im).squareRoot() / Double(max(samples.count, 1))
    }
}

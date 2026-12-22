import AVFoundation

extension CMSampleBuffer {
    /// Peak level from 0 (silence) to 1 (full scale). Returns 0 for formats other than 32-bit float.
    var peakLevel: Float {
        guard let format = formatDescription?.audioStreamBasicDescription, format.isFloat32 else { return 0 }
        var peak: Float = 0
        try? withAudioBufferList { list, _ in
            for buffer in list {
                for sample in UnsafeBufferPointer<Float>(buffer) { peak = max(peak, abs(sample)) }
            }
        }
        return min(peak, 1)
    }

    /// Multi-input audio interfaces can deliver many channels, which the AAC encoder rejects.
    /// Sums them to mono; buffers with one or two channels are returned unchanged.
    func downmixedIfNeeded() -> CMSampleBuffer? {
        guard let source = formatDescription?.audioStreamBasicDescription,
              source.mChannelsPerFrame > 2 else { return self }
        guard source.isFloat32,
              let format = AVAudioFormat(standardFormatWithSampleRate: source.mSampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(numSamples)),
              let out = mono.floatChannelData?[0]
        else { return nil }
        let frames = numSamples
        mono.frameLength = AVAudioFrameCount(frames)
        out.update(repeating: 0, count: frames)
        try? withAudioBufferList { list, _ in
            for buffer in list {
                let samples = UnsafeBufferPointer<Float>(buffer)
                let channels = Int(buffer.mNumberChannels)
                for i in 0..<min(frames * channels, samples.count) { out[i / channels] += samples[i] }
            }
        }
        for i in 0..<frames { out[i] = max(-1, min(1, out[i])) }
        return mono.sampleBuffer(at: presentationTimeStamp)
    }
}

extension AVAudioPCMBuffer {
    func sampleBuffer(at time: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(format.sampleRate)),
            presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription, sampleCount: CMItemCount(frameLength),
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
            let sample,
            CMSampleBufferSetDataBufferFromAudioBufferList(
                sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
                bufferList: audioBufferList) == noErr
        else { return nil }
        return sample
    }
}

private extension AudioStreamBasicDescription {
    var isFloat32: Bool {
        mFormatID == kAudioFormatLinearPCM && mFormatFlags & kAudioFormatFlagIsFloat != 0 && mBitsPerChannel == 32
    }
}

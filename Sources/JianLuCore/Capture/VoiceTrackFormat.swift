import AVFoundation

/// The format the noise-reduced voice track is written in.
///
/// macOS's voice-processing microphone hands over its one processed voice copied into
/// every hardware channel — 7 identical channels on a MacBook Air. Written as-is, exports
/// carried a 6.1-channel AAC track with the voice in the LFE and surround channels, a
/// layout plenty of players and chat apps handle badly. Narration is mono, and the
/// copies are identical, so keeping the first channel loses nothing.
public enum VoiceTrackFormat {
    /// Mono float32 at the microphone's own sample rate.
    public static func monoFormat(for input: AVAudioFormat) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate, channels: 1, interleaved: false)
    }

    /// The first channel of a float32 `buffer`, as a buffer in `mono`.
    public static func monoBuffer(from buffer: AVAudioPCMBuffer, format mono: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let source = buffer.floatChannelData,
              let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
              let destination = output.floatChannelData else {
            return nil
        }
        let frames = Int(buffer.frameLength)
        output.frameLength = buffer.frameLength
        if buffer.format.isInterleaved {
            let stride = Int(buffer.format.channelCount)
            for frame in 0..<frames {
                destination[0][frame] = source[0][frame * stride]
            }
        } else {
            destination[0].update(from: source[0], count: frames)
        }
        return output
    }
}

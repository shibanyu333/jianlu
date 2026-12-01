import CoreMedia
import QuartzCore

/// Use from the serial queue that delivers samples. Short peaks are retained
/// between UI updates, even when the audio device sends several buffers per tick.
struct MicrophonePeakMeter {
    private var pendingPeak: Float = 0
    private var lastUpdate: TimeInterval = 0

    mutating func append(_ sample: CMSampleBuffer) -> Float? {
        pendingPeak = max(pendingPeak, meterLevel(of: sample))
        let now = CACurrentMediaTime()
        guard now - lastUpdate >= 0.05 else { return nil }
        lastUpdate = now
        defer { pendingPeak = 0 }
        return pendingPeak
    }
}

/// Peak of one microphone buffer on a meter scale, −50 dBFS…0 dBFS mapped to 0…1.
private func meterLevel(of sampleBuffer: CMSampleBuffer) -> Float {
    guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
          let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
          let block = CMSampleBufferGetDataBuffer(sampleBuffer) else {
        return 0
    }
    var length = 0
    var data: UnsafeMutablePointer<CChar>?
    guard CMBlockBufferGetDataPointer(
        block,
        atOffset: 0,
        lengthAtOffsetOut: &length,
        totalLengthOut: nil,
        dataPointerOut: &data
    ) == kCMBlockBufferNoErr, let data, length > 0 else {
        return 0
    }

    var peak: Float = 0
    let raw = UnsafeRawPointer(data)
    if description.mFormatFlags & kAudioFormatFlagIsFloat != 0, description.mBitsPerChannel == 32 {
        let count = length / MemoryLayout<Float>.size
        let samples = raw.bindMemory(to: Float.self, capacity: count)
        for index in 0..<count {
            peak = max(peak, abs(samples[index]))
        }
    } else if description.mBitsPerChannel == 16 {
        let count = length / MemoryLayout<Int16>.size
        let samples = raw.bindMemory(to: Int16.self, capacity: count)
        for index in 0..<count {
            peak = max(peak, abs(Float(samples[index])) / 32_768)
        }
    } else {
        return 0
    }
    guard peak > 0 else { return 0 }
    return min(1, max(0, (20 * log10(peak) + 50) / 50))
}

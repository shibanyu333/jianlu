@preconcurrency import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

public enum CameraMovieWriterError: LocalizedError {
    case cannotCreateWriter

    public var errorDescription: String? {
        switch self {
        case .cannotCreateWriter:
            tr("无法创建摄像头视频写入器。", "Could not create the camera writer.")
        }
    }
}

/// Writes one camera take to a movie.
///
/// Every frame goes through `CameraFrameProcessor`, so the background and retouch are
/// baked into the file exactly as the live preview showed them. When the capture
/// session also carries the microphone, its sound goes into the same movie: frames and
/// sound are stamped by the one session clock, so the take is in sync by construction
/// rather than by an offset guessed afterwards.
///
/// Feed frames and sound from one serial queue.
public final class CameraMovieWriter: @unchecked Sendable {
    private let outputURL: URL
    private let recordsAudio: Bool
    /// The capture session's clock, used to express the first frame's timestamp in host
    /// time so a separately recorded voice track can be lined up against it.
    private let synchronizationClock: CMClock?
    private let preferencesLock = NSLock()
    private var preferences: RecordingPreferences
    private let processor = CameraFrameProcessor()
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private var assetWriter: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var firstSampleTime: CMTime?
    private var lastError: Error?
    private var isFinishing = false
    private let stateLock = NSLock()
    private var lastRenderedBuffer: CVPixelBuffer?
    private var storedFirstFrameHostTime: TimeInterval?
    private var storedStatistics = Statistics()

    /// What happened to a take's frames. A choppy movie has two very different causes —
    /// a camera delivering few frames (it slows down in dim light) or processing and
    /// encoding not keeping up — and these counters tell them apart.
    public struct Statistics: Sendable {
        public var framesOffered = 0
        public var framesWritten = 0
        public var framesSkippedWhileEncoderBusy = 0
        public var processingSeconds: Double = 0
        public var firstFrameTime: Double?
        public var lastFrameTime: Double?

        public var duration: Double {
            guard let firstFrameTime, let lastFrameTime else { return 0 }
            return max(0, lastFrameTime - firstFrameTime)
        }

        public var writtenFramesPerSecond: Double {
            duration > 0 ? Double(max(0, framesWritten - 1)) / duration : 0
        }

        public var averageProcessingMilliseconds: Double {
            framesWritten > 0 ? processingSeconds / Double(framesWritten) * 1000 : 0
        }
    }

    public init(
        outputURL: URL,
        preferences: RecordingPreferences,
        recordsAudio: Bool = false,
        synchronizationClock: CMClock? = nil
    ) throws {
        self.outputURL = outputURL
        self.preferences = preferences
        self.recordsAudio = recordsAudio
        self.synchronizationClock = synchronizationClock
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
    }

    /// What the capture side should hand over: mono 16-bit PCM at 48 kHz whatever the
    /// device's native format. One fixed format is what lets the writer create its
    /// sound input before any sound has arrived — inputs cannot be added once writing
    /// starts, and writing starts at the first frame.
    public static var microphoneSampleSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    public func updatePreferences(_ preferences: RecordingPreferences) {
        preferencesLock.lock()
        self.preferences = preferences
        preferencesLock.unlock()
    }

    /// Host-clock seconds at which the first written frame was captured, once there is
    /// one.
    public var firstFrameHostTime: TimeInterval? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedFirstFrameHostTime
    }

    public var statistics: Statistics {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedStatistics
    }

    /// The most recently written frame as a CGImage, so the live preview can show the
    /// take instead of processing the same camera buffer a second time. Copying pixels
    /// that are already rendered is far cheaper than re-running the background and
    /// retouch recipe, and it makes the preview the movie's pixels exactly.
    public func makePreviewImage() -> CGImage? {
        stateLock.lock()
        let buffer = lastRenderedBuffer
        stateLock.unlock()
        guard let buffer else { return nil }
        // Read back in the colour space it was rendered in, so nothing shifts.
        let image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: colorSpace])
        return ciContext.createCGImage(image, from: image.extent, format: .BGRA8, colorSpace: colorSpace)
    }

    public func append(_ sampleBuffer: CMSampleBuffer) {
        guard !isFinishing, lastError == nil else { return }
        updateStatistics { $0.framesOffered += 1 }

        autoreleasepool {
            do {
                try configureWriterIfNeeded(for: sampleBuffer)
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                      let assetWriter,
                      let writerInput,
                      let pixelBufferAdaptor else {
                    throw CameraMovieWriterError.cannotCreateWriter
                }

                let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                if firstSampleTime == nil {
                    guard assetWriter.startWriting() else {
                        throw assetWriter.error ?? CameraMovieWriterError.cannotCreateWriter
                    }
                    assetWriter.startSession(atSourceTime: presentationTime)
                    firstSampleTime = presentationTime
                    recordFirstFrameHostTime(presentationTime)
                }

                guard assetWriter.status == .writing else {
                    throw assetWriter.error ?? CameraMovieWriterError.cannotCreateWriter
                }
                guard writerInput.isReadyForMoreMediaData else {
                    updateStatistics { $0.framesSkippedWhileEncoderBusy += 1 }
                    return
                }
                guard let bufferPool = pixelBufferAdaptor.pixelBufferPool else {
                    throw CameraMovieWriterError.cannotCreateWriter
                }

                var outputBuffer: CVPixelBuffer?
                let createResult = CVPixelBufferPoolCreatePixelBuffer(nil, bufferPool, &outputBuffer)
                guard createResult == kCVReturnSuccess, let outputBuffer else {
                    throw CameraMovieWriterError.cannotCreateWriter
                }

                let processingStart = DispatchTime.now().uptimeNanoseconds
                let image = processor.processedImage(from: pixelBuffer, preferences: currentPreferences())
                ciContext.render(
                    image,
                    to: outputBuffer,
                    bounds: image.extent,
                    colorSpace: colorSpace
                )
                let processingSeconds = Double(DispatchTime.now().uptimeNanoseconds - processingStart) / 1_000_000_000
                stateLock.lock()
                lastRenderedBuffer = outputBuffer
                stateLock.unlock()

                if !pixelBufferAdaptor.append(outputBuffer, withPresentationTime: presentationTime) {
                    throw assetWriter.error ?? CameraMovieWriterError.cannotCreateWriter
                }
                let frameTime = CMTimeGetSeconds(presentationTime)
                updateStatistics {
                    $0.framesWritten += 1
                    $0.processingSeconds += processingSeconds
                    if $0.firstFrameTime == nil {
                        $0.firstFrameTime = frameTime
                    }
                    $0.lastFrameTime = frameTime
                }
            } catch {
                markFailed(error)
            }
        }
    }

    /// Sound from the same capture session. Anything captured before the first frame
    /// has no picture under it and the movie starts at that frame, so it is dropped
    /// rather than left to pad the opening.
    public func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard recordsAudio, !isFinishing, lastError == nil,
              let firstSampleTime,
              let assetWriter,
              let audioInput,
              assetWriter.status == .writing else {
            return
        }
        guard CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), firstSampleTime) >= 0 else { return }
        guard audioInput.isReadyForMoreMediaData else { return }
        if !audioInput.append(sampleBuffer) {
            markFailed(assetWriter.error ?? CameraMovieWriterError.cannotCreateWriter)
        }
    }

    public func finish(_ completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        isFinishing = true

        if let lastError {
            assetWriter?.cancelWriting()
            completion(.failure(lastError))
            return
        }

        guard let assetWriter, let writerInput else {
            completion(.failure(CameraMovieWriterError.cannotCreateWriter))
            return
        }

        guard assetWriter.status == .writing else {
            let error = assetWriter.error ?? CameraMovieWriterError.cannotCreateWriter
            assetWriter.cancelWriting()
            completion(.failure(error))
            return
        }

        writerInput.markAsFinished()
        audioInput?.markAsFinished()
        nonisolated(unsafe) let finishingWriter = assetWriter
        finishingWriter.finishWriting { [completion] in
            if finishingWriter.status == .completed {
                completion(.success(()))
            } else {
                completion(.failure(finishingWriter.error ?? CameraMovieWriterError.cannotCreateWriter))
            }
        }
    }

    private func configureWriterIfNeeded(for sampleBuffer: CMSampleBuffer) throws {
        guard assetWriter == nil else { return }
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            throw CameraMovieWriterError.cannotCreateWriter
        }

        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        let width = max(1, Int(dimensions.width))
        let height = max(1, Int(dimensions.height))

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: width * height * 6
                ]
            ]
        )
        input.expectsMediaDataInRealTime = true

        guard writer.canAdd(input) else {
            throw CameraMovieWriterError.cannotCreateWriter
        }
        writer.add(input)

        if recordsAudio {
            // Mono AAC, fed from `microphoneSampleSettings`. A voice needs nothing more.
            let soundInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 128_000
                ]
            )
            soundInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(soundInput) else {
                throw CameraMovieWriterError.cannotCreateWriter
            }
            writer.add(soundInput)
            audioInput = soundInput
        }

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        )

        assetWriter = writer
        writerInput = input
        pixelBufferAdaptor = adaptor
    }

    private func recordFirstFrameHostTime(_ presentationTime: CMTime) {
        let hostTime = synchronizationClock.map {
            CMSyncConvertTime(presentationTime, from: $0, to: CMClockGetHostTimeClock())
        } ?? presentationTime
        let seconds = CMTimeGetSeconds(hostTime)
        guard seconds.isFinite else { return }
        stateLock.lock()
        storedFirstFrameHostTime = seconds
        stateLock.unlock()
    }

    private func updateStatistics(_ change: (inout Statistics) -> Void) {
        stateLock.lock()
        change(&storedStatistics)
        stateLock.unlock()
    }

    private func currentPreferences() -> RecordingPreferences {
        preferencesLock.lock()
        let preferences = preferences
        preferencesLock.unlock()
        return preferences
    }

    private func markFailed(_ error: Error) {
        lastError = error
        isFinishing = true
        assetWriter?.cancelWriting()
    }
}

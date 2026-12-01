@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import JianLuCore
import os
import QuartzCore

enum CameraCaptureError: LocalizedError {
    case noCamera
    case cannotAddInput
    case cannotAddOutput
    case notRecording
    case noMicrophone
    case cannotAddMicrophone

    var errorDescription: String? {
        switch self {
        case .noCamera:
            tr("没有找到可用摄像头。", "No camera available.")
        case .cannotAddInput:
            tr("无法接入摄像头。", "Could not open the camera.")
        case .cannotAddOutput:
            tr("无法创建摄像头录制输出。", "Could not create the camera output.")
        case .notRecording:
            tr("当前没有正在进行的摄像头录制。", "No camera recording is running.")
        case .noMicrophone:
            tr("没有找到可用麦克风。", "No microphone available.")
        case .cannotAddMicrophone:
            tr("无法把麦克风接入摄像头会话。", "Could not add the microphone to the camera session.")
        }
    }
}

/// macOS's own camera effects from Control Center › 视频效果. The system applies them
/// before 简录 receives a frame, so they are in every take and none of 简录's switches
/// can turn them off — a system background replacement made 「背景 › 关闭」 look broken,
/// because the "real" picture 简录 received was already a gradient.
enum SystemCameraEffect: String, CaseIterable, Sendable {
    case backgroundReplacement
    case portrait
    case studioLight

    var displayName: String {
        switch self {
        case .backgroundReplacement:
            tr("背景替换", "Background")
        case .portrait:
            tr("人像虚化", "Portrait")
        case .studioLight:
            tr("影棚灯光", "Studio Light")
        }
    }
}

@MainActor
final class CameraCaptureService: NSObject, ObservableObject {
    @Published private(set) var isRecording = false
    /// System camera effects currently applied to the active camera.
    @Published private(set) var activeSystemEffects: [SystemCameraEffect] = []
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var processedPreviewImage: CGImage?
    /// `uniqueID` of the camera the session is actually feeding on, which is not always
    /// the one that was asked for — an unplugged pick falls back to the system default.
    @Published private(set) var activeDeviceID: String?
    /// Pixel size of the frames the camera actually delivers, so a view showing the
    /// whole picture can take its aspect ratio instead of cropping it.
    @Published private(set) var frameSize: CGSize?
    /// Peak level of the attached microphone on a 0…1 meter scale; 0 with none attached.
    @Published private(set) var microphoneLevel: Double = 0
    /// The microphone actually attached. "Follow the system default" resolves to a real
    /// device, and the studio names it so the presenter knows what is listening.
    @Published private(set) var attachedMicrophoneName: String?
    /// Why the studio's microphone could not be attached, when it could not.
    @Published private(set) var microphoneMessage: String?

    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let delegateProxy = CameraCaptureDelegateProxy()
    private let sampleCoordinator = CameraSampleCoordinator(previewPreferences: .defaults)
    private let sessionQueue = DispatchQueue(label: "com.local.JianLu.camera-session")
    private let videoQueue = DispatchQueue(label: "com.local.JianLu.camera-video")
    private let logger = Logger(subsystem: "com.local.JianLu", category: "Camera")
    private var configured = false
    private var videoInput: AVCaptureDeviceInput?
    private var microphoneInput: AVCaptureDeviceInput?
    /// The pick the attached microphone was resolved from (nil = system default), so
    /// asking again for the same pick does not tear the input down and rebuild it.
    private var attachedMicrophonePick: String?
    private var wantsMicrophoneMonitoring = false
    private var monitoredMicrophonePick: String?
    private var systemEffectsTimer: Timer?
    private var preferredDeviceID: String?
    private var sampleWriter: CameraMovieWriter?
    private(set) var currentOutputURL: URL?
    /// Set while the camera studio shows the live picture outside a take. The session
    /// then outlives each take, and the preview — the main thing on screen there — runs
    /// at the camera's full rate instead of the bubble's 15 fps.
    private(set) var isPreviewPinned = false
    /// Non-fatal problems from the last start (a microphone that could not join the
    /// session), for the recording controller to show with its own warnings.
    private(set) var startupWarnings: [String] = []
    private(set) var isRecordingMicrophone = false
    /// Host-clock seconds at which the last take's first frame was captured. A voice
    /// track written elsewhere is lined up against this rather than against when two
    /// start calls happened to return — that guess was tens of milliseconds off, which
    /// a corner bubble hides and a full-frame talking head shows as bad lip sync.
    private(set) var lastFirstFrameHostTime: TimeInterval?

    override init() {
        super.init()
        sampleCoordinator.previewImageHandler = { [weak self] image in
            Task { @MainActor [weak self] in
                self?.processedPreviewImage = image
            }
        }
        sampleCoordinator.frameSizeHandler = { [weak self] size in
            Task { @MainActor [weak self] in
                self?.frameSize = size
            }
        }
        sampleCoordinator.microphoneLevelHandler = { [weak self] level in
            Task { @MainActor [weak self] in
                // A late reading from a microphone that was just detached would leave
                // the meter stuck above zero.
                guard let self, self.microphoneInput != nil else { return }
                self.microphoneLevel = Double(level)
            }
        }
        delegateProxy.sampleHandler = { [sampleCoordinator] sampleBuffer in
            sampleCoordinator.append(sampleBuffer)
        }
        delegateProxy.audioSampleHandler = { [sampleCoordinator] sampleBuffer in
            sampleCoordinator.appendAudio(sampleBuffer)
        }
        delegateProxy.droppedFrameHandler = { [sampleCoordinator] in
            sampleCoordinator.recordLateFrameDrop()
        }
    }

    var previewSession: AVCaptureSession {
        session
    }

    var hasActiveRecording: Bool {
        sampleWriter != nil
    }

    func updatePreviewPreferences(_ preferences: RecordingPreferences) {
        sampleCoordinator.updatePreviewPreferences(preferences)
    }

    func updateRecordingPreferences(_ preferences: RecordingPreferences) {
        sampleCoordinator.updateRecordingPreferences(preferences)
    }

    /// Remembers which camera to use and, when the session is already live, swaps the
    /// input under it so the bubble changes immediately.
    ///
    /// Refuses to swap mid-recording on purpose: the writer fixes its dimensions from
    /// the first frame, so a camera with a different resolution would spend the rest of
    /// the take cropped into that frame. `AppState` disables the picker for the same
    /// reason; this guard is what makes it true rather than merely displayed.
    func selectDevice(_ deviceID: String?) {
        let normalized = (deviceID?.isEmpty ?? true) ? nil : deviceID
        guard preferredDeviceID != normalized else { return }
        preferredDeviceID = normalized
        guard configured, !hasActiveRecording else { return }
        applyPreferredDevice()
    }

    /// Keeps the camera studio's picture live between takes. Unpinning outside a take
    /// shuts the camera (and its microphone) down again.
    func setPreviewPinned(_ pinned: Bool) {
        guard isPreviewPinned != pinned else { return }
        isPreviewPinned = pinned
        sampleCoordinator.setPreviewFrameInterval(pinned ? 1.0 / 30.0 : 1.0 / 15.0)
        if pinned {
            startPreviewIfNeeded()
            applyMicrophoneMonitoring()
            startWatchingSystemEffects()
            return
        }
        stopWatchingSystemEffects()
        // A running take keeps its session; `stopRecording()` shuts it down after.
        guard !hasActiveRecording else { return }
        detachMicrophone()
        processedPreviewImage = nil
        sessionQueue.async { [session] in
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    /// Opens Control Center's video effects for 简录, where the system effects are switched.
    func openSystemVideoEffects() {
        AVCaptureDevice.showSystemUserInterface(.videoEffects)
    }

    private func startWatchingSystemEffects() {
        refreshSystemEffects()
        guard systemEffectsTimer == nil else { return }
        // The switches live in Control Center, so look once a second while the studio
        // shows the picture; the flags are cheap to read.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemEffects()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        systemEffectsTimer = timer
    }

    private func stopWatchingSystemEffects() {
        systemEffectsTimer?.invalidate()
        systemEffectsTimer = nil
        activeSystemEffects = []
    }

    private func refreshSystemEffects() {
        var effects: [SystemCameraEffect] = []
        if let device = videoInput?.device {
            if device.isBackgroundReplacementActive {
                effects.append(.backgroundReplacement)
            }
            if device.isPortraitEffectActive {
                effects.append(.portrait)
            }
            if device.isStudioLightActive {
                effects.append(.studioLight)
            }
        }
        if effects != activeSystemEffects {
            activeSystemEffects = effects
        }
    }

    /// Keeps the chosen microphone live on the session while the studio is open, so its
    /// level meter shows the very device the next take will record.
    func setMicrophoneMonitoring(_ enabled: Bool, preferredID: String?) {
        wantsMicrophoneMonitoring = enabled
        monitoredMicrophonePick = Self.normalizedPick(preferredID)
        // A take's microphone is fixed when it starts, like its camera.
        guard !hasActiveRecording else { return }
        applyMicrophoneMonitoring()
    }

    /// Everything that changes the session — inputs, outputs, begin/commit — runs on
    /// `sessionQueue`, the queue that also starts and stops it.
    ///
    /// `startRunning` enumerates the session's inputs internally, so mutating them from
    /// another thread at that moment aborts the process with a
    /// mutation-during-enumeration exception. Measured: attaching the studio's
    /// monitoring microphone from the main actor a second after the studio opened,
    /// while `startRunning()` was still going on the session queue.
    func configureIfNeeded() throws {
        guard !configured else { return }

        guard let camera = MediaDeviceCatalog.camera(preferredID: preferredDeviceID) else {
            throw CameraCaptureError.noCamera
        }
        let input = try AVCaptureDeviceInput(device: camera)
        let session = session
        let videoOutput = videoOutput
        let delegateProxy = delegateProxy
        let videoQueue = videoQueue

        try sessionQueue.sync {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            session.sessionPreset = .high

            guard session.canAddInput(input) else {
                throw CameraCaptureError.cannotAddInput
            }
            session.addInput(input)

            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(delegateProxy, queue: videoQueue)

            guard session.canAddOutput(videoOutput) else {
                throw CameraCaptureError.cannotAddOutput
            }
            session.addOutput(videoOutput)
            Self.applyMirroring(to: videoOutput)
        }

        videoInput = input
        activeDeviceID = camera.uniqueID
        configured = true
    }

    /// Swaps the running session's input to whatever `preferredDeviceID` now resolves
    /// to. Keeps the old input when the new one cannot be opened, so a bad pick leaves
    /// a working camera rather than a black bubble.
    private func applyPreferredDevice() {
        guard let camera = MediaDeviceCatalog.camera(preferredID: preferredDeviceID) else {
            lastErrorMessage = CameraCaptureError.noCamera.errorDescription
            return
        }
        guard camera.uniqueID != activeDeviceID else { return }

        let previousInput = videoInput
        let session = session
        let videoOutput = videoOutput
        let result: Result<AVCaptureDeviceInput, Error> = sessionQueue.sync {
            session.beginConfiguration()
            defer {
                session.commitConfiguration()
                // The connection is rebuilt with the new input, so the explicit
                // mirroring the export pipeline assumes is reapplied every swap.
                Self.applyMirroring(to: videoOutput)
            }
            if let previousInput {
                session.removeInput(previousInput)
            }
            do {
                let input = try AVCaptureDeviceInput(device: camera)
                guard session.canAddInput(input) else {
                    throw CameraCaptureError.cannotAddInput
                }
                session.addInput(input)
                return .success(input)
            } catch {
                if let previousInput, session.canAddInput(previousInput) {
                    session.addInput(previousInput)
                }
                return .failure(error)
            }
        }

        switch result {
        case .success(let input):
            videoInput = input
            activeDeviceID = camera.uniqueID
            lastErrorMessage = nil
        case .failure(let error):
            lastErrorMessage = error.localizedDescription
        }
        // The previous device's last processed frame would otherwise stay on screen
        // until the new camera delivers one.
        processedPreviewImage = nil
    }

    private static func applyMirroring(to videoOutput: AVCaptureVideoDataOutput) {
        guard let connection = videoOutput.connection(with: .video), connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = true
    }

    func startPreviewIfNeeded() {
        do {
            try configureIfNeeded()
            sessionQueue.async { [session] in
                if !session.isRunning {
                    session.startRunning()
                }
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Starts a take. With `recordsMicrophone` the chosen microphone joins the camera's
    /// own session and its sound is written into the camera movie — used by camera-only
    /// takes, whose sound must line up with a face that fills the frame.
    func startRecording(preferences: RecordingPreferences, recordsMicrophone: Bool = false) async throws -> URL {
        var outputURL: URL?
        startupWarnings = []
        lastFirstFrameHostTime = nil
        do {
            selectDevice(preferences.cameraDeviceID)
            try configureIfNeeded()
            var capturesSound = false
            if recordsMicrophone {
                let pick = Self.normalizedPick(preferences.microphoneDeviceID)
                do {
                    if microphoneInput == nil || attachedMicrophonePick != pick {
                        try attachMicrophone(pick: pick)
                    }
                    capturesSound = true
                } catch {
                    startupWarnings.append(
                        tr("麦克风无法接入，本次只录画面：", "The microphone could not join — recording picture only: ")
                            + error.localizedDescription
                    )
                }
            }
            await startSessionIfNeeded()
            try await Task.sleep(nanoseconds: 300_000_000)

            let recordingURL = try RecordingFileStore.makeRecordingURL(
                prefix: "camera",
                directoryPath: preferences.recordingDirectoryPath
            )
            outputURL = recordingURL
            let writer = try CameraMovieWriter(
                outputURL: recordingURL,
                preferences: preferences,
                recordsAudio: capturesSound,
                synchronizationClock: session.synchronizationClock
            )
            isRecordingMicrophone = capturesSound
            sampleWriter = writer
            currentOutputURL = recordingURL
            sampleCoordinator.setWriter(writer)
            if let device = videoInput?.device {
                logger.notice("Camera take starting on \(device.localizedName, privacy: .public), \(CMTimeGetSeconds(device.activeVideoMinFrameDuration), format: .fixed(precision: 4))–\(CMTimeGetSeconds(device.activeVideoMaxFrameDuration), format: .fixed(precision: 4)) s per frame, sound in movie: \(capturesSound)")
            }

            isRecording = true
            lastErrorMessage = nil
            return recordingURL
        } catch {
            await cleanupAfterFailedStart(outputURL: outputURL)
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    private func startSessionIfNeeded() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [session] in
                if !session.isRunning {
                    session.startRunning()
                }
                continuation.resume()
            }
        }
    }

    func stopRecording() async throws {
        guard let writer = sampleWriter else {
            throw CameraCaptureError.notRecording
        }
        let failedOutputURL = currentOutputURL

        isRecording = false
        isRecordingMicrophone = false
        // A stop queued during startup can arrive before the first frame has
        // opened the writer. Keep accepting samples briefly so the take is playable.
        let deadline = ContinuousClock.now + .seconds(1)
        while writer.statistics.framesWritten == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
            if Task.isCancelled { break }
        }
        sampleCoordinator.clearWriter()
        // Drop the last composited frame so a stopped bubble doesn't freeze on it. The
        // studio goes straight back to its live picture, so there it stays.
        if !isPreviewPinned {
            processedPreviewImage = nil
        }

        do {
            try await finish(writer: writer)
            lastFirstFrameHostTime = writer.firstFrameHostTime
            logTakeStatistics(writer.statistics)
            sampleWriter = nil
            currentOutputURL = nil
            lastErrorMessage = nil
            applyMicrophoneMonitoring()
            await stopSessionUnlessPinned()
        } catch {
            sampleWriter = nil
            currentOutputURL = nil
            lastErrorMessage = error.localizedDescription
            applyMicrophoneMonitoring()
            await stopSessionUnlessPinned()
            if let failedOutputURL {
                try? FileManager.default.removeItem(at: failedOutputURL)
            }
            throw error
        }
    }

    /// `log show --predicate 'subsystem == "com.local.JianLu" AND category == "Camera"'`
    /// tells a camera that delivered few frames from processing that could not keep up.
    private func logTakeStatistics(_ statistics: CameraMovieWriter.Statistics) {
        let lateDrops = sampleCoordinator.lateFrameDrops
        logger.notice("Camera take finished: \(statistics.framesWritten) frames in \(statistics.duration, format: .fixed(precision: 2)) s = \(statistics.writtenFramesPerSecond, format: .fixed(precision: 1)) fps; camera delivered \(statistics.framesOffered), capture dropped \(lateDrops) as late, \(statistics.framesSkippedWhileEncoderBusy) skipped while the encoder was busy; \(statistics.averageProcessingMilliseconds, format: .fixed(precision: 1)) ms per frame to process")
    }

    private func finish(writer: CameraMovieWriter) async throws {
        try await withCheckedThrowingContinuation { continuation in
            videoQueue.async { [writer] in
                writer.finish { result in
                    continuation.resume(with: result)
                }
            }
        }
    }

    private func stopSessionIfRunning() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [session] in
                if session.isRunning {
                    session.stopRunning()
                }
                continuation.resume()
            }
        }
    }

    private func stopSessionUnlessPinned() async {
        guard !isPreviewPinned else { return }
        await stopSessionIfRunning()
    }

    private func cleanupAfterFailedStart(outputURL: URL?) async {
        isRecording = false
        isRecordingMicrophone = false
        sampleWriter = nil
        currentOutputURL = nil
        sampleCoordinator.clearWriter()
        applyMicrophoneMonitoring()
        await stopSessionUnlessPinned()
        if let outputURL {
            try? FileManager.default.removeItem(at: outputURL)
        }
    }

    // MARK: - Microphone on the camera session

    /// Attaches or detaches the monitoring microphone to match what the studio wants.
    /// Outside the studio nothing listens, so screen takes never hold the microphone
    /// through the camera session (they record it through their own paths).
    private func applyMicrophoneMonitoring() {
        guard wantsMicrophoneMonitoring, isPreviewPinned else {
            detachMicrophone()
            return
        }
        guard microphoneInput == nil || attachedMicrophonePick != monitoredMicrophonePick else { return }
        do {
            try attachMicrophone(pick: monitoredMicrophonePick)
            microphoneMessage = nil
        } catch {
            microphoneMessage = error.localizedDescription
        }
    }

    /// Puts the chosen microphone on the camera's own session. Its sound is then
    /// stamped by the clock that stamps the frames, and any input device works —
    /// including the input-only USB microphones the voice-processing engine cannot
    /// drive.
    private func attachMicrophone(pick: String?) throws {
        detachMicrophone()
        guard let microphone = MediaDeviceCatalog.microphone(preferredID: pick) else {
            throw CameraCaptureError.noMicrophone
        }
        let input = try AVCaptureDeviceInput(device: microphone)
        let session = session
        let audioOutput = audioOutput
        let delegateProxy = delegateProxy
        let videoQueue = videoQueue

        // On the session queue, like every other change to the session.
        try sessionQueue.sync {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard session.canAddInput(input) else {
                throw CameraCaptureError.cannotAddMicrophone
            }
            session.addInput(input)
            audioOutput.audioSettings = CameraMovieWriter.microphoneSampleSettings
            audioOutput.setSampleBufferDelegate(delegateProxy, queue: videoQueue)
            guard session.canAddOutput(audioOutput) else {
                session.removeInput(input)
                throw CameraCaptureError.cannotAddMicrophone
            }
            session.addOutput(audioOutput)
        }

        microphoneInput = input
        attachedMicrophonePick = pick
        attachedMicrophoneName = microphone.localizedName
    }

    private func detachMicrophone() {
        let session = session
        let audioOutput = audioOutput
        let microphoneInput = microphoneInput
        guard microphoneInput != nil || session.outputs.contains(where: { $0 === audioOutput }) else { return }

        sessionQueue.sync {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            if let microphoneInput {
                session.removeInput(microphoneInput)
            }
            if session.outputs.contains(where: { $0 === audioOutput }) {
                session.removeOutput(audioOutput)
            }
        }

        self.microphoneInput = nil
        attachedMicrophonePick = nil
        attachedMicrophoneName = nil
        microphoneLevel = 0
    }

    private static func normalizedPick(_ deviceID: String?) -> String? {
        (deviceID?.isEmpty ?? true) ? nil : deviceID
    }
}

private final class CameraSampleCoordinator: @unchecked Sendable {
    var previewImageHandler: (@Sendable (CGImage?) -> Void)?
    var frameSizeHandler: (@Sendable (CGSize) -> Void)?
    var microphoneLevelHandler: (@Sendable (Float) -> Void)?

    private let processor = CameraFrameProcessor()
    private let preferencesLock = NSLock()
    private let writerLock = NSLock()
    private let previewQueue = DispatchQueue(label: "com.local.JianLu.camera-preview")
    private let statisticsLock = NSLock()
    private var lateDropCount = 0
    private var isPreviewCopyInFlight = false
    private var previewPreferences: RecordingPreferences
    private var previewFrameInterval: TimeInterval = 1.0 / 15.0
    private var writer: CameraMovieWriter?
    // Only touched on the camera queue.
    private var lastPreviewUpdateTime: TimeInterval = 0
    private var lastFrameSize: CGSize = .zero
    private var microphonePeaks = MicrophonePeakMeter()

    init(previewPreferences: RecordingPreferences) {
        self.previewPreferences = previewPreferences
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        reportFrameSizeIfChanged(sampleBuffer)
        // `writer` is mutated from the main actor (start/stop/failed-start) while
        // frames arrive here on the camera video queue. Take a strong reference
        // under the lock, then release it before doing the per-frame work so a
        // concurrent `clearWriter()` can't race the ARC release of this reference.
        writerLock.lock()
        let writer = self.writer
        writerLock.unlock()
        writer?.append(sampleBuffer)
        publishProcessedPreviewIfNeeded(from: sampleBuffer)
    }

    /// Microphone buffers from the camera session: into the take when one is being
    /// written, and into the studio's level meter either way.
    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        writerLock.lock()
        let writer = self.writer
        writerLock.unlock()
        writer?.appendAudio(sampleBuffer)
        publishMicrophoneLevelIfNeeded(from: sampleBuffer)
    }

    func setWriter(_ writer: CameraMovieWriter) {
        writerLock.lock()
        self.writer = writer
        writerLock.unlock()
        statisticsLock.lock()
        lateDropCount = 0
        statisticsLock.unlock()
    }

    /// Frames the capture output threw away because the camera queue was still busy
    /// with an earlier one. Counted only during a take.
    func recordLateFrameDrop() {
        writerLock.lock()
        let isTakeRunning = writer != nil
        writerLock.unlock()
        guard isTakeRunning else { return }
        statisticsLock.lock()
        lateDropCount += 1
        statisticsLock.unlock()
    }

    var lateFrameDrops: Int {
        statisticsLock.lock()
        defer { statisticsLock.unlock() }
        return lateDropCount
    }

    func clearWriter() {
        writerLock.lock()
        writer = nil
        writerLock.unlock()
    }

    func updatePreviewPreferences(_ preferences: RecordingPreferences) {
        preferencesLock.lock()
        previewPreferences = preferences
        let needsProcessedPreview = preferences.needsProcessedCameraPreview
        preferencesLock.unlock()

        if !needsProcessedPreview {
            previewImageHandler?(nil)
        }
    }

    func setPreviewFrameInterval(_ interval: TimeInterval) {
        preferencesLock.lock()
        previewFrameInterval = interval
        preferencesLock.unlock()
    }

    func updateRecordingPreferences(_ preferences: RecordingPreferences) {
        writerLock.lock()
        let writer = self.writer
        writerLock.unlock()
        writer?.updatePreferences(preferences)
    }

    private func reportFrameSizeIfChanged(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard size != lastFrameSize else { return }
        lastFrameSize = size
        frameSizeHandler?(size)
    }

    private func publishProcessedPreviewIfNeeded(from sampleBuffer: CMSampleBuffer) {
        preferencesLock.lock()
        let preferences = previewPreferences
        let interval = previewFrameInterval
        preferencesLock.unlock()

        let now = CACurrentMediaTime()
        // A little slack, so frame-delivery jitter cannot halve a 30 fps preview.
        guard now - lastPreviewUpdateTime >= interval * 0.9 else { return }
        guard preferences.needsProcessedCameraPreview else { return }

        lastPreviewUpdateTime = now

        // While recording, the writer already ran person segmentation for this exact
        // frame (with the same preferences). Reuse its processed output instead of
        // running Vision a second time on the same buffer — the duplicate pass was
        // dropping frames whenever background replacement or beauty was on.
        writerLock.lock()
        let activeWriter = writer
        writerLock.unlock()
        if let activeWriter {
            // And copy it out on a queue of its own: the camera queue is the take's time
            // budget, and a 1080p copy on it for every preview frame was time the next
            // camera frame did not get. One copy at a time; a busy copier skips a frame.
            statisticsLock.lock()
            let copierIsBusy = isPreviewCopyInFlight
            isPreviewCopyInFlight = true
            statisticsLock.unlock()
            guard !copierIsBusy else { return }
            previewQueue.async { [weak self] in
                let image = activeWriter.makePreviewImage()
                guard let self else { return }
                self.statisticsLock.lock()
                self.isPreviewCopyInFlight = false
                self.statisticsLock.unlock()
                if let image {
                    self.previewImageHandler?(image)
                }
            }
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let image = processor.makePreviewImage(from: pixelBuffer, preferences: preferences) else { return }
        previewImageHandler?(image)
    }

    private func publishMicrophoneLevelIfNeeded(from sampleBuffer: CMSampleBuffer) {
        if let peak = microphonePeaks.append(sampleBuffer) {
            microphoneLevelHandler?(peak)
        }
    }
}

private extension RecordingPreferences {
    var needsProcessedCameraPreview: Bool {
        cameraBackgroundStyle != .original
            || cameraBackgroundBlur != .off
            || cameraBeauty.isEnabled
    }
}

/// One delegate for both outputs: the two protocols share the same callback, and the
/// output tells frames and sound apart.
private final class CameraCaptureDelegateProxy: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    var sampleHandler: ((CMSampleBuffer) -> Void)?
    var audioSampleHandler: ((CMSampleBuffer) -> Void)?
    var droppedFrameHandler: (() -> Void)?

    func captureOutput(
        _ output: AVCaptureOutput,
        didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard !(output is AVCaptureAudioDataOutput) else { return }
        droppedFrameHandler?()
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output is AVCaptureAudioDataOutput {
            audioSampleHandler?(sampleBuffer)
        } else {
            sampleHandler?(sampleBuffer)
        }
    }
}

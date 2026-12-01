@preconcurrency import AVFoundation
import Combine
import JianLuCore

@MainActor
final class SelectionMicrophoneMonitor: ObservableObject {
    @Published private(set) var level = 0.0
    @Published private(set) var caption = ""
    private let queue = DispatchQueue(label: "com.local.JianLu.selection-microphone")
    private var generation = 0
    private var session: AVCaptureSession?
    private var delegate: SelectionAudioDelegate?
    private var disconnected: NSObjectProtocol?

    func start(enabled: Bool, preferredID: String?) {
        stop()
        guard enabled else {
            caption = tr("麦克风已关闭", "Microphone off")
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            caption = tr("麦克风未授权", "Microphone access needed")
            return
        }
        guard let device = MediaDeviceCatalog.microphone(preferredID: preferredID) else {
            caption = tr("未找到麦克风", "No microphone found")
            return
        }
        let session = AVCaptureSession()
        self.session = session
        let token = generation
        caption = tr("正在连接麦克风…", "Connecting microphone…")
        let delegate = SelectionAudioDelegate { [weak self] level in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.level = Double(level)
            }
        }
        self.delegate = delegate
        disconnected = NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                self.start(enabled: true, preferredID: preferredID)
            }
        }
        let queue = queue
        queue.async { [weak self] in
            let output = AVCaptureAudioDataOutput()
            var available = false
            if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                session.addInput(input)
                if session.canAddOutput(output) {
                    output.audioSettings = CameraMovieWriter.microphoneSampleSettings
                    output.setSampleBufferDelegate(delegate, queue: queue)
                    session.addOutput(output)
                    session.startRunning()
                    available = session.isRunning
                }
            }
            let started = available
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.caption = started ? device.localizedName : tr("麦克风不可用", "Microphone unavailable")
            }
        }
    }

    func stop() {
        generation &+= 1
        if let disconnected { NotificationCenter.default.removeObserver(disconnected) }
        disconnected = nil
        let previous = session
        session = nil
        delegate = nil
        level = 0
        if let previous {
            queue.async {
                if previous.isRunning { previous.stopRunning() }
                for input in previous.inputs { previous.removeInput(input) }
            }
        }
    }

    /// The take can open the same device as soon as the preview releases it.
    func waitForRelease() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}

private final class SelectionAudioDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private var meter = MicrophonePeakMeter()
    private let publish: @Sendable (Float) -> Void

    init(publish: @escaping @Sendable (Float) -> Void) {
        self.publish = publish
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let value = meter.append(sampleBuffer) { publish(value) }
    }
}

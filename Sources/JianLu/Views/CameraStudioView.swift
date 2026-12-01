import JianLuCore
import SwiftUI

/// Camera-only recording: the presenter and their voice, no screen.
///
/// The stage shows the processed camera feed — while a take runs, literally the frames
/// it just wrote — so the background and retouch seen here are exactly what ends up in
/// the movie. Devices, background and retouch sit beside it, so the presenter tunes
/// them while looking at the result instead of in a settings window.
struct CameraStudioView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var cameraService: CameraCaptureService
    @ObservedObject private var deviceCatalog = MediaDeviceCatalog.shared

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                CameraStudioStage(cameraService: cameraService)
                Divider()
                CameraStudioControlBar()
            }
            .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            CameraStudioInspector(cameraService: cameraService, deviceCatalog: deviceCatalog)
                .frame(width: 330)
        }
        // Re-render every label when the language preference changes.
        .id(appState.preferences.language)
        .onAppear {
            // A default-device swap in System Settings posts no notification.
            deviceCatalog.refresh()
        }
    }
}

// MARK: - Stage

private struct CameraStudioStage: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var cameraService: CameraCaptureService

    var body: some View {
        ZStack {
            Color.black
            if appState.permissionSnapshot.cameraGranted {
                // Framed at the camera's own aspect ratio, so the fill never crops: the
                // stage shows the whole frame the take records.
                CameraPreviewView(
                    session: cameraService.previewSession,
                    processedImage: cameraService.processedPreviewImage
                )
                .aspectRatio(frameAspectRatio, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    CameraTakeBadge()
                        .padding(12)
                }
                .overlay(alignment: .bottom) {
                    if !cameraService.activeSystemEffects.isEmpty {
                        SystemEffectsBanner(effects: cameraService.activeSystemEffects) {
                            cameraService.openSystemVideoEffects()
                        }
                        .padding(12)
                    }
                }
                .padding(16)

                if cameraService.frameSize == nil, let problem = cameraService.lastErrorMessage {
                    StageMessage(systemImage: "video.slash", title: problem)
                }
            } else {
                StageMessage(
                    systemImage: "video.slash",
                    title: tr("需要摄像头权限", "Camera access needed"),
                    detail: tr("允许后这里会显示你的实时画面。", "Once allowed, your live picture shows up here.")
                ) {
                    HStack {
                        Button(tr("允许使用摄像头", "Allow camera")) {
                            appState.activateCameraStudioPreview()
                        }
                        Button(tr("打开系统设置", "Open System Settings")) {
                            appState.openCameraPrivacySettings()
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var frameAspectRatio: CGFloat {
        guard let size = cameraService.frameSize, size.width > 0, size.height > 0 else {
            return 16.0 / 9.0
        }
        return size.width / size.height
    }
}

private struct StageMessage<Actions: View>: View {
    let systemImage: String
    let title: String
    var detail: String?
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 34))
                .foregroundStyle(.white.opacity(0.7))
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.7))
            }
            actions()
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }
}

private extension StageMessage where Actions == EmptyView {
    init(systemImage: String, title: String, detail: String? = nil) {
        self.init(systemImage: systemImage, title: title, detail: detail) { EmptyView() }
    }
}

/// Says out loud that macOS, not 简录, is changing the picture — otherwise a system
/// background replacement reads as 简录's 「背景 › 关闭」 not working.
private struct SystemEffectsBanner: View {
    let effects: [SystemCameraEffect]
    let openVideoEffects: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    tr("macOS「视频效果」正在处理摄像头：", "macOS Video Effects are changing the camera: ")
                        + effects.map(\.displayName).joined(separator: tr("、", ", "))
                )
                .font(.callout.weight(.semibold))
                Text(
                    tr(
                        "这是系统加的，不是简录做的：简录的「背景 › 关闭」管不到它，录出来也会带上。",
                        "The system applies this, not JianLu — JianLu's Background › Off cannot remove it, and it is recorded too."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(tr("去关闭", "Turn off…"), action: openVideoEffects)
        }
        .padding(12)
        .frame(maxWidth: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Recording dot and the length of what the movie will contain (pauses excluded).
private struct CameraTakeBadge: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        if appState.activeCaptureMode == .camera, appState.isRecording {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                HStack(spacing: 6) {
                    Circle()
                        .fill(appState.isPaused ? Color.orange : Color.red)
                        .frame(width: 9, height: 9)
                    Text(badgeText)
                        .font(.callout.monospacedDigit().weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())
            }
        }
    }

    private var badgeText: String {
        let seconds = Int(appState.cameraTakeElapsed)
        let clock = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        return appState.isPaused ? tr("已暂停 ", "Paused ") + clock : clock
    }
}

// MARK: - Controls

private struct CameraStudioControlBar: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        HStack(spacing: 10) {
            Button {
                appState.toggleCameraTakeIntent()
            } label: {
                Label(recordTitle, systemImage: appState.activeCaptureMode == .camera ? "stop.fill" : "record.circle")
                    .font(.headline)
                    .frame(minWidth: 132)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(.red)
            .disabled(!canPressRecord)

            if isTakeRunning {
                Button {
                    appState.togglePauseIntent()
                } label: {
                    Label(
                        appState.isPaused ? tr("继续", "Resume") : tr("暂停", "Pause"),
                        systemImage: appState.isPaused ? "play.fill" : "pause.fill"
                    )
                }
                .controlSize(.large)
                .disabled(appState.isStoppingRecording)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(appState.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let warning = appState.lastErrorMessage {
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .help(warning)
                }
            }

            Spacer(minLength: 8)

            if let projectID = appState.lastCameraTakeProjectID, !isTakeRunning {
                Button {
                    appState.openProjectInEditor(projectID)
                } label: {
                    Label(tr("去剪辑导出", "Edit & export"), systemImage: "scissors")
                }
                .controlSize(.large)
            }
        }
        .padding(12)
    }

    private var isTakeRunning: Bool {
        appState.activeCaptureMode == .camera && appState.isRecording
    }

    private var canPressRecord: Bool {
        if appState.activeCaptureMode == .camera {
            return !appState.isStoppingRecording && !appState.stopRequestedDuringStartup
        }
        guard appState.permissionSnapshot.cameraGranted, appState.activeCaptureMode != .screen else { return false }
        return !appState.isStartingRecording && !appState.isStoppingRecording
    }

    private var recordTitle: String {
        switch appState.activeCaptureMode {
        case .camera:
            if appState.isStoppingRecording { return tr("正在保存…", "Saving…") }
            if appState.stopRequestedDuringStartup { return tr("正在停止…", "Stopping…") }
            return tr("结束录制", "Stop")
        case .screen:
            return tr("正在录屏", "Screen recording")
        case nil:
            return tr("开始录制", "Record")
        }
    }
}

// MARK: - Inspector

private struct CameraStudioInspector: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var cameraService: CameraCaptureService
    @ObservedObject var deviceCatalog: MediaDeviceCatalog

    var body: some View {
        Form {
            Section {
                MediaDevicePicker(
                    title: tr("摄像头", "Camera"),
                    devices: deviceCatalog.cameras,
                    selection: $appState.preferences.cameraDeviceID,
                    isLocked: appState.isDeviceSelectionLocked
                )
                Toggle(tr("录入声音", "Record sound"), isOn: $appState.preferences.microphoneEnabled)
                    .disabled(appState.isDeviceSelectionLocked)
                MediaDevicePicker(
                    title: tr("麦克风", "Microphone"),
                    devices: deviceCatalog.microphones,
                    selection: $appState.preferences.microphoneDeviceID,
                    isLocked: appState.isDeviceSelectionLocked
                )
                .disabled(!appState.preferences.microphoneEnabled)
                if appState.preferences.microphoneEnabled {
                    MicrophoneLevelRow(
                        level: cameraService.microphoneLevel,
                        deviceName: cameraService.attachedMicrophoneName,
                        problem: cameraService.microphoneMessage
                    )
                }
                Toggle(tr("麦克风降噪", "Noise reduction"), isOn: $appState.preferences.microphoneNoiseReductionEnabled)
                    .disabled(!appState.preferences.microphoneEnabled || appState.isDeviceSelectionLocked)
                Button {
                    deviceCatalog.refresh()
                } label: {
                    Label(tr("重新扫描设备", "Rescan devices"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            } header: {
                StudioSectionHeader(tr("设备", "Devices"), systemImage: "camera")
            } footer: {
                StudioFootnote(devicesFootnote)
            }

            Section {
                CameraBackgroundControls()
                if cameraService.activeSystemEffects.contains(.backgroundReplacement) {
                    Button {
                        cameraService.openSystemVideoEffects()
                    } label: {
                        Label(
                            tr("系统「视频效果 › 背景」开着，去关闭", "System Video Effects › Background is on — turn it off"),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                    }
                    .foregroundStyle(.orange)
                }
            } header: {
                StudioSectionHeader(tr("背景", "Background"), systemImage: "photo")
            }

            Section {
                SettingsSlider(title: tr("磨皮", "Smoothing"), value: $appState.preferences.cameraBeauty.smoothing, range: 0...1)
                SettingsSlider(title: tr("美白", "Whitening"), value: $appState.preferences.cameraBeauty.whitening, range: 0...1)
                SettingsSlider(title: tr("瘦脸", "Face slimming"), value: $appState.preferences.cameraBeauty.faceSlimming, range: 0...1)
                HStack {
                    Spacer()
                    Button(tr("自然", "Natural")) {
                        appState.preferences.cameraBeauty = .natural
                    }
                    Button(tr("精致", "Refined")) {
                        appState.preferences.cameraBeauty = .refined
                    }
                    Button(tr("全部关闭", "Turn all off")) {
                        appState.preferences.cameraBeauty = .off
                    }
                }
                .controlSize(.small)
            } header: {
                StudioSectionHeader(tr("美颜", "Retouch"), systemImage: "sparkles")
            } footer: {
                StudioFootnote(
                    tr(
                        "左边的画面就是成片：背景和美颜会原样录进视频，录制中调整也会立即生效。",
                        "The picture on the left is the movie: background and retouch are recorded exactly as shown, and changes apply even mid-take."
                    )
                )
            }
        }
        .formStyle(.grouped)
    }

    private var devicesFootnote: String {
        if appState.isDeviceSelectionLocked {
            return tr(
                "录制过程中不能换摄像头或麦克风，结束这一段后即可切换。",
                "The camera and microphone are fixed for the take; stop it to switch."
            )
        }
        return tr(
            "录的就是这里选中的摄像头和麦克风；「跟随系统默认」会用系统设置里当前的设备。说几句话，电平条在跳就说明收到声音了。",
            "The take records exactly the camera and microphone chosen here; Follow system default uses whatever System Settings selects. Say a few words — a moving level bar means the microphone hears you."
        )
    }
}

/// Live level of the microphone the next take will record, plus which device that is.
private struct MicrophoneLevelRow: View {
    let level: Double
    let deviceName: String?
    let problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                    Capsule()
                        .fill(level > 0.9 ? Color.orange : Color.accentColor)
                        .frame(width: max(0, geometry.size.width * min(1, level)))
                }
            }
            .frame(height: 6)
            .animation(.linear(duration: 0.08), value: level)

            Text(caption)
                .font(.caption)
                .foregroundStyle(problem == nil ? Color.secondary : Color.orange)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 2)
    }

    private var caption: String {
        if let problem { return problem }
        if let deviceName { return tr("正在收音：", "Listening: ") + deviceName }
        return tr("麦克风尚未接入", "Microphone not connected yet")
    }
}

private struct StudioSectionHeader: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

private struct StudioFootnote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

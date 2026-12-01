import AppKit
import AVFoundation
import Foundation
import JianLuCore
import UniformTypeIdentifiers

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var isRecording = false
    /// Whether the HID event tap that intercepts and suppresses native screenshot
    /// shortcuts is currently alive. The "Mac 同款替代" preset only works while this
    /// is true; otherwise the app is on the listen-only fallback and can neither
    /// replace nor block the system ⇧⌘3/4/5 behavior.
    @Published var captureShortcutInterceptionActive = false
    @Published var cameraEnabled = RecordingPreferences.defaults.cameraEnabled {
        didSet {
            guard preferences.cameraEnabled != cameraEnabled else { return }
            preferences.cameraEnabled = cameraEnabled
        }
    }
    @Published var statusMessage = tr("准备录制客户方案讲解", "Ready to record")
    @Published var permissionSnapshot = PermissionService.snapshot()
    @Published var recentProjects: [RecordingProject] = AppState.loadRecentProjects() {
        didSet {
            if recentProjects.count < oldValue.count || recentProjects.first?.id != oldValue.first?.id {
                editHistories = editHistories.filter { id, _ in recentProjects.contains { $0.id == id } }
            }
            AppState.saveRecentProjects(recentProjects)
        }
    }
    @Published var lastErrorMessage: String?
    private var editHistories: [UUID: TimelineEditHistory] = [:]
    @Published var selectedProjectID: UUID?
    @Published var exportMessages: [UUID: String] = [:]
    @Published var isExporting = false
    @Published var activeExportProjectID: UUID?
    @Published var exportProgress: Double = 0
    @Published var isCancellingExport = false
    @Published var isStoppingRecording = false
    @Published var isStartingRecording = false
    @Published var isPreparingRegionSelection = false
    @Published var isSelectingRegion = false
    @Published var isPreparingScreenshot = false
    @Published var isSelectingScreenshot = false
    @Published var isPaused = false
    /// Which kind of take is starting, running or stopping; nil when idle. Screen and
    /// camera-only takes are mutually exclusive — they share the camera, the microphone
    /// and the pause clock.
    @Published private(set) var activeCaptureMode: RecordingCaptureMode?
    @Published private(set) var isCameraStudioOpen = false
    /// The camera take that was just saved, so the studio can offer to open it.
    @Published private(set) var lastCameraTakeProjectID: UUID?
    /// Mirrors the macOS login item state; macOS owns it, so this is refreshed rather
    /// than persisted alongside the other preferences.
    @Published var launchAtLoginState: LaunchAtLoginService.State = .disabled
    @Published var renderedPreviewURLs: [UUID: URL] = [:]
    @Published var renderedPreviewMessages: [UUID: String] = [:]
    @Published var preferences: RecordingPreferences = AppState.loadPreferences() {
        didSet {
            AppState.savePreferences(preferences)
            if isSelectingRegion && (preferences.microphoneEnabled != oldValue.microphoneEnabled || preferences.microphoneDeviceID != oldValue.microphoneDeviceID) {
                regionSelectionController.microphoneMonitor.start(enabled: preferences.microphoneEnabled, preferredID: preferences.microphoneDeviceID)
            }
            if preferences.cameraBackgroundStyle != .original {
                lastCameraBackgroundReplacement = preferences.cameraBackgroundStyle
            }
            L10n.setLanguage(preferences.language)
            syncCameraPreferences(preferences)
            overlayService.zoomMouseButton = preferences.zoomMouseButton
            hotkeyService.updateCaptureShortcutPreset(preferences.captureShortcutPreset)
        }
    }

    let captureService = CaptureService()
    let cameraCaptureService = CameraCaptureService()
    let microphoneCaptureService = MicrophoneCaptureService()
    let overlayService = OverlayService()
    private let screenshotCaptureService = ScreenshotCaptureService()
    private var exportTask: Task<Void, Never>?
    private let hotkeyService = HotkeyService()
    private let regionSelectionController = CaptureRegionSelectionWindowController()
    private let captureToast = CaptureToastWindowController()
    private lazy var cameraStudioController = CameraStudioWindowController(appState: self)
    private var statusBarController: StatusBarController?
    private static let preferencesKey = "com.local.JianLu.recordingPreferences"
    private static let recentProjectLimit = 20

    private var activeScreenRecordingURL: URL?
    private var activeCameraRecordingURL: URL?
    private var activeMicrophoneRecordingURL: URL?
    private var activeRecordingPreferences: RecordingPreferences?
    private var activeCameraRecordingOffset: TimeInterval = 0
    private var activeMicrophoneRecordingOffset: TimeInterval = 0
    /// The still captured the instant a screenshot was triggered; the selection is made
    /// on it and the final image is cropped out of it. Nil when the freeze preference is
    /// off or the grab failed, in which case the live screen is captured on confirm.
    private var frozenScreenshot: (image: CGImage, region: RecordingRegion)?
    /// A stop pressed before the recording finished starting; honoured once it is up.
    @Published private(set) var stopRequestedDuringStartup = false
    private var recordingStartedAt: Date?
    private var pauseStartedAt: TimeInterval?
    private var pausedRanges: [(start: TimeInterval, end: TimeInterval)] = []
    private var renderedPreviewTasks: [UUID: Task<Void, Never>] = [:]
    /// The replacement last picked, so switching 替换 back on returns to it.
    private var lastCameraBackgroundReplacement: CameraBackgroundStyle = .office

    init() {
        if preferences.cameraBackgroundStyle != .original {
            lastCameraBackgroundReplacement = preferences.cameraBackgroundStyle
        }
        L10n.setLanguage(preferences.language)
        // The default was evaluated before the language was known.
        statusMessage = tr("准备录制客户方案讲解", "Ready to record")
        cameraEnabled = preferences.cameraEnabled
        cameraCaptureService.updatePreviewPreferences(preferences)
        overlayService.cameraFrame = preferences.cameraFrame
        overlayService.cameraShape = preferences.cameraShape
        overlayService.zoomMouseButton = preferences.zoomMouseButton
        selectedProjectID = recentProjects.first?.id
        launchAtLoginState = LaunchAtLoginService.state
        startHotkeyMonitoring()
        statusBarController = StatusBarController(appState: self)
    }

    private func startHotkeyMonitoring() {
        hotkeyService.start(
            zoomShortcutProvider: { [weak self] in
                self?.preferences.zoomShortcut ?? .controlOptionCommandZ
            },
            captureShortcutPresetProvider: { [weak self] in
                self?.preferences.captureShortcutPreset ?? .jianLuDefault
            },
            handler: { [weak self] action in
                self?.handleHotkey(action)
            }
        )
        captureShortcutInterceptionActive = hotkeyService.isEventTapActive
    }

    private func restartHotkeyMonitoringIfAuthorized() {
        // Keep the published flag honest whenever permissions are re-checked.
        if hotkeyService.isEventTapActive {
            captureShortcutInterceptionActive = true
            return
        }
        // The suppressing HID tap needs Accessibility; Input Monitoring helps the
        // NSEvent fallback. Retry whenever either was just granted — it is cheap and
        // sometimes lights up the tap without a full restart. If it still fails, the
        // UI surfaces a restart hint (macOS often only applies the grant on relaunch).
        let snapshot = PermissionService.snapshot()
        guard snapshot.shortcutAccessibilityGranted || snapshot.shortcutInputMonitoringGranted else {
            captureShortcutInterceptionActive = false
            return
        }
        startHotkeyMonitoring()
    }

    /// Whether the current preset promises to replace the native screenshot
    /// shortcuts but the interception tap is not actually running. In this state
    /// ⇧⌘3/4/5 still trigger macOS, not 简录, and the user must grant Accessibility
    /// and relaunch.
    var captureShortcutNeedsInterception: Bool {
        preferences.captureShortcutPreset == .macReplacement && !captureShortcutInterceptionActive
    }

    /// Relaunch 简录 so a freshly granted TCC permission (Accessibility / Input
    /// Monitoring) takes effect for the HID event tap.
    func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    func toggleRecordingIntent() {
        guard !isStoppingRecording else {
            statusMessage = tr("正在停止录制，请稍候", "Stopping the recording…")
            return
        }
        if isRecording {
            Task {
                await stopRecording()
            }
            return
        }
        guard !isStartingRecording else {
            // The control bar is already on screen while ScreenCaptureKit spins up, so
            // this press used to land on a dead button. Remember it and stop as soon as
            // the recording is actually running.
            stopRequestedDuringStartup = true
            overlayService.setFinishing(true)
            statusMessage = tr("正在启动录制，启动完成后会立即结束", "Starting the recording — it will stop as soon as it is up")
            return
        }
        overlayService.setFinishing(false)
        guard !isPreparingRegionSelection else {
            statusMessage = tr("正在准备选择区域，请稍候", "Preparing the area picker…")
            return
        }
        guard !isPreparingScreenshot, !isSelectingScreenshot else {
            statusMessage = tr("请先完成或取消当前截图", "Finish or cancel the current screenshot first")
            return
        }

        if isSelectingRegion {
            regionSelectionController.confirmSelection()
        } else {
            isPreparingRegionSelection = true
            statusMessage = tr("正在检查权限并准备选择区域...", "Checking permissions and preparing the area picker…")
            Task {
                await beginRegionSelection()
            }
        }
    }

    func takeScreenshotIntent() {
        guard !isRecording, !isStoppingRecording, !isStartingRecording else {
            statusMessage = tr("录制进行中，请先停止录制后再截图", "Stop the recording before taking a screenshot")
            return
        }
        guard !isPreparingScreenshot else {
            statusMessage = tr("正在准备截图，请稍候", "Preparing the screenshot…")
            return
        }
        guard !isPreparingRegionSelection else {
            statusMessage = tr("正在准备录制区域，请稍候", "Preparing the recording area…")
            return
        }

        if isSelectingScreenshot {
            regionSelectionController.confirmSelection()
        } else if isSelectingRegion {
            statusMessage = tr("请先完成或取消当前录制区域选择", "Finish or cancel the recording area selection first")
        } else {
            isPreparingScreenshot = true
            statusMessage = tr("正在准备截图...", "Preparing the screenshot…")
            Task {
                await beginScreenshotSelection()
            }
        }
    }

    func takeFullScreenshotIntent() {
        guard !isRecording, !isStoppingRecording, !isStartingRecording else {
            statusMessage = tr("录制进行中，请先停止录制后再截图", "Stop the recording before taking a screenshot")
            return
        }
        guard !isPreparingScreenshot, !isSelectingScreenshot else {
            statusMessage = tr("正在处理截图，请稍候", "Working on the screenshot…")
            return
        }
        guard !isPreparingRegionSelection, !isSelectingRegion else {
            statusMessage = tr("请先完成或取消当前录制区域选择", "Finish or cancel the recording area selection first")
            return
        }

        isPreparingScreenshot = true
        statusMessage = tr("正在截取全屏...", "Capturing the full screen…")
        Task {
            await beginScreenshotSelection(fullScreen: true)
        }
    }

    func toggleCameraIntent() {
        guard !isStartingRecording else {
            statusMessage = tr("正在启动录制，请稍候", "Starting the recording…")
            return
        }

        if activeCaptureMode == .camera {
            statusMessage = tr("摄像头模式下整个画面就是摄像头，没有头像框可开关", "In camera mode the camera is the whole picture — there is no bubble to toggle")
            return
        }

        if isRecording {
            toggleRecordingCameraVisibility()
            return
        }

        cameraEnabled.toggle()
        statusMessage = cameraEnabled ? tr("摄像头头像框已开启", "Camera bubble on") : tr("摄像头头像框已关闭", "Camera bubble off")
    }

    private func toggleRecordingCameraVisibility() {
        guard cameraCaptureService.hasActiveRecording else {
            overlayService.setCameraVisibility(false)
            statusMessage = cameraEnabled ? tr("本次录制未包含摄像头轨道，下次录制会再次尝试开启", "No camera track in this recording; the next one will try again") : tr("本次录制未包含摄像头轨道", "This recording has no camera track")
            return
        }

        let nextVisibility = !overlayService.cameraVisible
        overlayService.setCameraVisibility(nextVisibility)
        statusMessage = nextVisibility ? tr("摄像头头像框已显示", "Camera bubble shown") : tr("摄像头头像框已隐藏", "Camera bubble hidden")
    }

    /// Whether the camera/microphone pickers have to sit still. Both writers lock onto
    /// the current device's format when a take starts — the camera's frame size comes
    /// from its first frame — so a mid-take swap would silently damage the recording
    /// rather than change it.
    var isDeviceSelectionLocked: Bool {
        isRecording || isStartingRecording || isStoppingRecording
    }

    private func updateDefaultCameraLayout(frame: NormalizedRect, shape: CameraFrameShape) {
        guard preferences.cameraFrame != frame || preferences.cameraShape != shape else { return }
        preferences.cameraFrame = frame
        preferences.cameraShape = shape
    }

    func updateDefaultCameraSize(_ size: Double) {
        let frame = preferences.cameraFrame.resizedCameraFrame(size: size)
        guard preferences.cameraFrame != frame else { return }
        preferences.cameraFrame = frame
    }

    private func syncCameraPreferences(_ preferences: RecordingPreferences) {
        overlayService.setCameraLayout(frame: preferences.cameraFrame, shape: preferences.cameraShape)
        syncCameraProcessingPreferences(preferences)
        syncStudioMicrophoneMonitoring()
    }

    private func syncCameraProcessingPreferences(_ preferences: RecordingPreferences) {
        cameraCaptureService.updatePreviewPreferences(preferences)
        cameraCaptureService.selectDevice(preferences.cameraDeviceID)
        guard cameraCaptureService.hasActiveRecording else { return }

        cameraCaptureService.updateRecordingPreferences(preferences)
        guard var activeRecordingPreferences else { return }
        activeRecordingPreferences.cameraBackgroundStyle = preferences.cameraBackgroundStyle
        activeRecordingPreferences.cameraBackgroundBlur = preferences.cameraBackgroundBlur
        activeRecordingPreferences.cameraBeauty = preferences.cameraBeauty
        activeRecordingPreferences.cameraBackgroundImagePath = preferences.cameraBackgroundImagePath
        self.activeRecordingPreferences = activeRecordingPreferences
    }

    var microphoneEnabledForCurrentTake: Bool {
        activeRecordingPreferences?.microphoneEnabled ?? preferences.microphoneEnabled
    }

    var noiseReductionForCurrentTake: Bool {
        activeRecordingPreferences?.microphoneNoiseReductionEnabled ?? preferences.microphoneNoiseReductionEnabled
    }

    var missingRecordingPermissions: [String] {
        permissionSnapshot.missingDescriptions(cameraEnabled: cameraEnabled, microphoneEnabled: preferences.microphoneEnabled)
    }

    func requestPermissions() {
        let snapshotBeforeRequest = PermissionService.snapshot()
        if !snapshotBeforeRequest.screenRecordingGranted {
            PermissionService.requestScreenRecordingAccess()
            statusMessage = tr("请在系统设置中允许“简录”屏幕录制权限，然后重新打开 App", "Allow Screen Recording for JianLu in System Settings, then reopen the app")
        }
        if !snapshotBeforeRequest.shortcutMonitoringGranted {
            PermissionService.requestShortcutMonitoringAccess()
            statusMessage = tr("请在系统设置中允许“简录”辅助功能和输入监控权限，否则缩放快捷键不会生效", "Allow Accessibility and Input Monitoring for JianLu, otherwise the zoom shortcut will not work")
        }

        Task {
            permissionSnapshot = await PermissionService.requestMediaAccess(
                cameraEnabled: cameraEnabled,
                microphoneEnabled: preferences.microphoneEnabled
            )
            restartHotkeyMonitoringIfAuthorized()
            if missingRecordingPermissions.isEmpty {
                statusMessage = tr("权限已就绪，可以开始录制", "All permissions granted — ready to record")
            } else {
                statusMessage = tr("还缺少权限：", "Still missing: ") + missingRecordingPermissions.joined(separator: tr("、", ", "))
            }
        }
    }

    func refreshPermissions() {
        permissionSnapshot = PermissionService.snapshot()
        restartHotkeyMonitoringIfAuthorized()
        launchAtLoginState = LaunchAtLoginService.state
    }

    /// Turn the macOS login item on or off. macOS may still ask the user to approve it,
    /// which the settings UI surfaces.
    func setLaunchAtLogin(_ enabled: Bool) {
        if let errorMessage = LaunchAtLoginService.set(enabled) {
            lastErrorMessage = errorMessage
        }
        launchAtLoginState = LaunchAtLoginService.state
        statusMessage = launchAtLoginState.isOn
            ? tr("已设置开机自启动", "JianLu will start at login")
            : tr("已关闭开机自启动", "JianLu will not start at login")
    }

    func openLoginItemsSettings() {
        LaunchAtLoginService.openLoginItemsSettings()
    }

    func openScreenRecordingSettings() {
        PermissionService.openScreenRecordingSettings()
    }

    func openShortcutMonitoringSettings() {
        PermissionService.openShortcutMonitoringSettings()
    }

    func openAccessibilitySettings() {
        PermissionService.openAccessibilitySettings()
    }

    func openInputMonitoringSettings() {
        PermissionService.openInputMonitoringSettings()
    }

    private func beginRegionSelection() async {
        guard await ensureRecordingPermissions() else {
            isPreparingRegionSelection = false
            return
        }

        isPreparingRegionSelection = false
        isSelectingRegion = true
        lastErrorMessage = nil
        statusMessage = tr("拖拽选择录制区域，然后点击“开始录制”", "Drag to pick the recording area, then press Start")
        regionSelectionController.show(
            initialRegion: preferences.lastSelectedRegion,
            microphoneEnabled: preferences.microphoneEnabled,
            microphoneDeviceID: preferences.microphoneDeviceID,
            onStart: { [weak self] region in
                Task { @MainActor [weak self] in
                    await self?.startRecording(region: region)
                }
            },
            onCancel: { [weak self] in
                self?.cancelRegionSelection()
            }
        )
        AppWindowUtility.minimizeMainWindows()
    }

    private func cancelRegionSelection() {
        regionSelectionController.hide()
        isSelectingRegion = false
        statusMessage = tr("已取消录制", "Recording cancelled")
        AppWindowUtility.restoreMainWindows()
    }

    private func beginScreenshotSelection(fullScreen: Bool = false) async {
        refreshPermissions()
        guard permissionSnapshot.screenRecordingGranted else {
            PermissionService.requestScreenRecordingAccess()
            refreshPermissions()
            isPreparingScreenshot = false
            statusMessage = tr("请在系统设置中允许“简录”屏幕录制权限，然后重新打开 App 再截图", "Allow Screen Recording for JianLu in System Settings, then reopen the app to capture")
            lastErrorMessage = tr("截图需要屏幕录制权限。macOS 授权后通常需要重新打开 App。", "Screenshots need Screen Recording access. macOS usually applies it only after a relaunch.")
            return
        }

        guard let fullScreenRegion = regionSelectionController.preferredFullScreenRegion() else {
            isPreparingScreenshot = false
            statusMessage = tr("没有找到可截图的显示器", "No display available to capture")
            lastErrorMessage = tr("没有找到可截图的显示器。", "No display available to capture.")
            return
        }

        frozenScreenshot = nil
        if preferences.screenshotFreezesScreen,
           let image = try? await screenshotCaptureService.captureFrozenScreen(
               region: fullScreenRegion,
               includeAppWindows: preferences.includeAppInterface
           ) {
            frozenScreenshot = (image, fullScreenRegion)
        }

        isPreparingScreenshot = false
        guard let screen = regionSelectionController.screen(matching: fullScreenRegion) else {
            frozenScreenshot = nil
            statusMessage = tr("显示器已变更，请重新截图", "The display changed. Take the screenshot again.")
            lastErrorMessage = statusMessage
            return
        }
        isSelectingScreenshot = true
        lastErrorMessage = nil
        statusMessage = frozenScreenshot == nil
            ? tr("拖拽选择截图区域，或单击自动框选的窗口", "Drag to select an area, or click a highlighted window")
            : tr("画面已冻结：拖拽选择截图区域，或单击自动框选的窗口", "Screen frozen — drag to select an area, or click a highlighted window")
        AppWindowUtility.beginCaptureSession()
        showScreenshotSelectionPanel(initialRegion: fullScreen ? fullScreenRegion : nil, on: screen)
        if fullScreen {
            regionSelectionController.beginCapturePhase()
            await captureScreenshot(region: fullScreenRegion, rememberRegion: false)
        }
    }

    private func cancelScreenshotSelection() {
        AppWindowUtility.endCaptureSession()
        regionSelectionController.hide()
        frozenScreenshot = nil
        isSelectingScreenshot = false
        isPreparingScreenshot = false
        statusMessage = tr("已取消截图", "Screenshot cancelled")
    }

    private func showScreenshotSelectionPanel(initialRegion: RecordingRegion?, on screen: NSScreen) {
        regionSelectionController.show(
            initialRegion: initialRegion,
            on: screen,
            purpose: .screenshot,
            frozenScreen: frozenScreenshot?.image,
            onStart: { [weak self] region in
                Task { @MainActor [weak self] in
                    await self?.captureScreenshot(region: region, rememberRegion: true)
                }
            },
            onCancel: { [weak self] in
                self?.cancelScreenshotSelection()
            },
            onFinish: { [weak self] renderedImage in
                self?.finishScreenshotEditing(renderedImage)
            },
            onCopy: { [weak self] renderedImage in
                self?.copyScreenshotAndClose(renderedImage)
            },
            onSave: { [weak self] renderedImage in
                self?.saveScreenshot(renderedImage)
            }
        )
    }

    private func captureScreenshot(region: RecordingRegion?, rememberRegion: Bool) async {
        isPreparingScreenshot = false
        if rememberRegion, let region {
            preferences.lastSelectedRegion = region
        }

        // Frozen path: the pixels were already grabbed when the shortcut fired, so just
        // crop them. Nothing has to be hidden and no settle delay is needed.
        if let frozenScreenshot,
           let region,
           region.displayID == frozenScreenshot.region.displayID,
           let cropped = screenshotCaptureService.crop(
               frozenScreenshot.image,
               to: region,
               displayPointSize: CGSize(width: frozenScreenshot.region.width, height: frozenScreenshot.region.height)
           ) {
            self.frozenScreenshot = nil
            regionSelectionController.beginEditing(image: cropped)
            isSelectingScreenshot = true
            statusMessage = tr("截图已就绪，可标注、涂鸦、添加文字或马赛克", "Screenshot ready — annotate, add text or mosaic")
            lastErrorMessage = nil
            return
        }

        frozenScreenshot = nil
        // Live path: the selection overlay has to get out of the frame first.
        regionSelectionController.hideForCapture()
        statusMessage = tr("正在生成截图...", "Building the screenshot…")
        try? await Task.sleep(nanoseconds: 120_000_000)

        do {
            let image = try await screenshotCaptureService.capture(
                region: region,
                includeAppWindows: preferences.includeAppInterface
            )
            regionSelectionController.beginEditing(image: image)
            isSelectingScreenshot = true
            statusMessage = tr("截图已就绪，可标注、涂鸦、添加文字或马赛克", "Screenshot ready — annotate, add text or mosaic")
            lastErrorMessage = nil
        } catch {
            AppWindowUtility.endCaptureSession(showingMainWindow: true)
            regionSelectionController.hide()
            isSelectingScreenshot = false
            lastErrorMessage = error.localizedDescription
            statusMessage = tr("截图失败：", "Screenshot failed: ") + error.localizedDescription
        }
    }

    private func finishScreenshotEditing(_ image: CGImage) {
        let copied = preferences.screenshotAutoCopyOnFinish ? copyScreenshot(image) : nil
        if copied == nil {
            statusMessage = tr("截图已完成", "Screenshot done")
            lastErrorMessage = nil
        }
        closeScreenshotEditing()
        announceCopyResult(copied)
    }

    private func copyScreenshotAndClose(_ image: CGImage) {
        let copied = copyScreenshot(image)
        closeScreenshotEditing()
        announceCopyResult(copied)
    }

    private func closeScreenshotEditing(showingMainWindow: Bool = false) {
        // Focus goes back first: once the overlay is gone AppKit would pick the next
        // active app itself, and 简录 winning that lottery is exactly the main window
        // popping up in the user's face after every screenshot.
        AppWindowUtility.endCaptureSession(showingMainWindow: showingMainWindow)
        regionSelectionController.hide()
        frozenScreenshot = nil
        isSelectingScreenshot = false
        isPreparingScreenshot = false
    }

    private func saveScreenshot(_ image: CGImage) {
        // The default recordings folder and a fresh screenshot name are only the
        // starting point — the panel is where the user picks the real destination.
        let directory = RecordingFileStore.recordingsDirectory(path: preferences.recordingDirectoryPath)
        let suggestedName = (try? RecordingFileStore.makeRecordingURL(
            prefix: "screenshot",
            extension: "png",
            directoryPath: preferences.recordingDirectoryPath
        ))?.lastPathComponent ?? "screenshot.png"

        guard let url = regionSelectionController.presentSavePanel(
            suggestedName: suggestedName,
            directory: directory
        ) else {
            // Cancelling the panel goes back to the editor with every markup still
            // there; it must not end the screenshot.
            statusMessage = tr("已取消保存截图", "Screenshot save cancelled")
            return
        }
        writeScreenshot(image, to: url)
    }

    private func writeScreenshot(_ image: CGImage, to url: URL) {
        do {
            try screenshotCaptureService.writePNG(image, to: url)
            statusMessage = tr("截图已保存：", "Screenshot saved: ") + url.lastPathComponent
            lastErrorMessage = nil
            // Saving finishes the screenshot the same way copying does. It used to leave
            // the editor open with no visible sign anything had happened — the status
            // line lives in the main window, which is stashed for the whole capture
            // session — so the button read as broken and got pressed over and over.
            closeScreenshotEditing()
            captureToast.show(
                title: tr("截图已保存", "Screenshot saved"),
                detail: url.lastPathComponent,
                revealing: url
            )
        } catch {
            lastErrorMessage = error.localizedDescription
            statusMessage = tr("保存截图失败：", "Could not save the screenshot: ") + error.localizedDescription
            // The only case that wants the window back: the reason nothing was written
            // is waiting in it.
            closeScreenshotEditing(showingMainWindow: true)
        }
    }

    /// - Returns: whether the image reached the clipboard.
    private func copyScreenshot(_ image: CGImage) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let nsImage = NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
        if pasteboard.writeObjects([nsImage]) {
            statusMessage = tr("已复制带标注的截图", "Annotated screenshot copied")
            lastErrorMessage = nil
            return true
        }
        statusMessage = tr("复制截图失败", "Could not copy the screenshot")
        lastErrorMessage = tr("系统剪贴板暂时不可用。", "The system clipboard is unavailable right now.")
        return false
    }

    /// Nil means no copy was attempted, so there is nothing to confirm.
    private func announceCopyResult(_ copied: Bool?) {
        guard let copied else { return }
        captureToast.show(
            title: copied
                ? tr("截图已复制", "Screenshot copied")
                : tr("复制截图失败", "Could not copy the screenshot"),
            detail: copied
                ? tr("可直接粘贴到聊天或文档", "Paste it straight into a chat or document")
                : tr("系统剪贴板暂时不可用", "The clipboard is unavailable right now"),
            symbol: copied ? "doc.on.doc.fill" : "exclamationmark.triangle.fill"
        )
    }

    private func ensureRecordingPermissions() async -> Bool {
        refreshPermissions()
        if !permissionSnapshot.screenRecordingGranted {
            PermissionService.requestScreenRecordingAccess()
            refreshPermissions()
            statusMessage = tr("请在系统设置中允许“简录”屏幕录制权限，然后重新打开 App 再开始录制", "Allow Screen Recording for JianLu in System Settings, then reopen the app to record")
            lastErrorMessage = tr("屏幕录制权限尚未就绪。macOS 授权后通常需要重新打开 App。", "Screen Recording access is not ready. macOS usually applies it only after a relaunch.")
            isRecording = false
            return false
        }
        if !permissionSnapshot.shortcutMonitoringGranted {
            PermissionService.requestShortcutMonitoringAccess()
            refreshPermissions()
            if !permissionSnapshot.shortcutMonitoringGranted {
                statusMessage = tr("快捷键权限未完全就绪，仍可录屏；按住缩放快捷键可能无效", "Shortcut permissions are incomplete — recording still works, but hold-to-zoom may not")
                lastErrorMessage = tr("快捷键权限未完全就绪，仍可录屏；按住缩放快捷键可能无效，请使用顶部栏“鼠标放大”。", "Shortcut permissions are incomplete — recording still works, but hold-to-zoom may not. Use the toolbar's mouse zoom instead.")
            }
        }

        permissionSnapshot = await PermissionService.requestMediaAccess(
            cameraEnabled: cameraEnabled,
            microphoneEnabled: preferences.microphoneEnabled
        )

        switch RecordingPermissionGate.decision(
            for: permissionSnapshot.recordingState,
            cameraEnabled: cameraEnabled,
            microphoneEnabled: preferences.microphoneEnabled
        ) {
        case .allowed:
            return true
        case .needsScreenRecordingPermission:
            PermissionService.requestScreenRecordingAccess()
            refreshPermissions()
            statusMessage = tr("请在系统设置中允许“简录”屏幕录制权限，然后重新打开 App 再开始录制", "Allow Screen Recording for JianLu in System Settings, then reopen the app to record")
            lastErrorMessage = tr("屏幕录制权限尚未就绪。macOS 授权后通常需要重新打开 App。", "Screen Recording access is not ready. macOS usually applies it only after a relaunch.")
            isRecording = false
            return false
        case .missingMediaPermissions(let missing):
            // Screen recording is granted here (otherwise the gate returns
            // needsScreenRecordingPermission). Camera/microphone are optional, so
            // degrade to a screen-only recording instead of blocking entirely. The
            // unauthorized tracks are skipped in startRecording based on the snapshot.
            statusMessage = tr("未授权", "No access to ") + missing.joined(separator: tr("、", ", ")) + tr("，本次只录制屏幕", " — recording the screen only")
            lastErrorMessage = tr("未授权：", "No access to: ") + missing.joined(separator: tr("、", ", ")) + tr("。本次只录制屏幕，可在系统设置授权后重新录制。", ". Recording the screen only; grant access in System Settings and record again.")
            return true
        }
    }

    private func startRecording(region: RecordingRegion) async {
        regionSelectionController.hide()
        isSelectingRegion = false
        isStartingRecording = true
        activeCaptureMode = .screen
        stopRequestedDuringStartup = false
        statusMessage = tr("正在启动录制...", "Starting the recording…")
        await regionSelectionController.microphoneMonitor.waitForRelease()
        preferences.lastSelectedRegion = region
        let recordingPreferences = preferences
        activeRecordingPreferences = recordingPreferences
        AppWindowUtility.minimizeMainWindows()
        activeCameraRecordingOffset = 0
        activeMicrophoneRecordingOffset = 0
        var actualRecordingPreferences = recordingPreferences
        var startupWarnings: [String] = []
        var cameraEnabledForRecording = cameraEnabled
        var microphoneNoiseReductionEnabledForRecording = recordingPreferences.microphoneNoiseReductionEnabled
        var cameraRecordingStartedAt: Date?
        var microphoneRecordingStartedAt: Date?

        do {
            if !PermissionService.snapshot().shortcutMonitoringGranted {
                startupWarnings.append(tr("快捷键权限未完全就绪，仍可录屏；按住缩放快捷键可能无效，可使用顶部栏“鼠标放大”。", "Shortcut permissions are incomplete — recording still works, but hold-to-zoom may not. Use the toolbar's mouse zoom instead."))
            }

            // Only attempt the camera when it is actually authorized. Configuring the
            // session without permission yields a black, silent camera track rather
            // than a thrown error, so guard on the snapshot and degrade cleanly.
            let cameraAuthorized = permissionSnapshot.cameraGranted
            if cameraEnabled && cameraAuthorized {
                if !MediaDeviceCatalog.isAvailable(preferredID: recordingPreferences.cameraDeviceID, mediaType: .video) {
                    startupWarnings.append(tr("所选摄像头已断开，本次改用系统默认摄像头。", "The selected camera is disconnected — recording with the system default camera instead."))
                }
                do {
                    activeCameraRecordingURL = try await cameraCaptureService.startRecording(preferences: recordingPreferences)
                    cameraRecordingStartedAt = Date()
                } catch {
                    cameraEnabledForRecording = false
                    actualRecordingPreferences.cameraEnabled = false
                    activeCameraRecordingURL = nil
                    startupWarnings.append(tr("摄像头不可用，已继续只录屏幕：", "Camera unavailable — recording the screen only: ") + error.localizedDescription)
                }
            } else if cameraEnabled {
                cameraEnabledForRecording = false
                actualRecordingPreferences.cameraEnabled = false
                activeCameraRecordingURL = nil
                startupWarnings.append(tr("摄像头未授权，本次只录制屏幕。可在系统设置 → 隐私与安全性 → 摄像头 授权后重新录制。", "Camera access denied — recording the screen only. Grant it in System Settings › Privacy & Security › Camera and record again."))
            }

            let microphoneAuthorized = permissionSnapshot.microphoneGranted
            if recordingPreferences.microphoneEnabled && !microphoneAuthorized {
                actualRecordingPreferences.microphoneEnabled = false
                microphoneNoiseReductionEnabledForRecording = false
                actualRecordingPreferences.microphoneNoiseReductionEnabled = false
                startupWarnings.append(tr("麦克风未授权，本次不录制讲解声音。可在系统设置 → 隐私与安全性 → 麦克风 授权后重新录制。", "Microphone access denied — no narration in this recording. Grant it in System Settings › Privacy & Security › Microphone."))
            }

            // The noise-reduced path reports its own device fallback from inside the
            // audio engine; this covers the ScreenCaptureKit path, which silently
            // accepts a nil device ID and records the system default instead.
            if recordingPreferences.microphoneEnabled
                && microphoneAuthorized
                && !recordingPreferences.microphoneNoiseReductionEnabled
                && !MediaDeviceCatalog.isAvailable(preferredID: recordingPreferences.microphoneDeviceID, mediaType: .audio) {
                startupWarnings.append(tr("所选麦克风已断开，本次改用系统默认麦克风。", "The selected microphone is disconnected — recording with the system default microphone instead."))
            }

            if recordingPreferences.microphoneEnabled && microphoneAuthorized && recordingPreferences.microphoneNoiseReductionEnabled {
                do {
                    activeMicrophoneRecordingURL = try microphoneCaptureService.startRecording(preferences: recordingPreferences)
                    microphoneRecordingStartedAt = Date()
                    startupWarnings.append(contentsOf: microphoneCaptureService.startupWarnings)
                } catch {
                    activeMicrophoneRecordingURL = nil
                    microphoneNoiseReductionEnabledForRecording = false
                    actualRecordingPreferences.microphoneNoiseReductionEnabled = false
                    startupWarnings.append(contentsOf: microphoneCaptureService.startupWarnings)
                    startupWarnings.append(tr("麦克风降噪不可用，已改用普通麦克风录制：", "Noise reduction unavailable — recording with the plain microphone: ") + error.localizedDescription)
                }
            }

            activeRecordingPreferences = actualRecordingPreferences
            overlayService.setCameraLayout(frame: recordingPreferences.cameraFrame, shape: recordingPreferences.cameraShape)

            overlayService.beginRecording(
                cameraService: cameraCaptureService,
                cameraEnabled: cameraEnabledForRecording,
                recordingRegion: region,
                screenFrameProvider: { [weak self] in
                    self?.captureService.latestScreenFrame()
                },
                onStop: { [weak self] in
                    self?.toggleRecordingIntent()
                },
                onTogglePause: { [weak self] in
                    self?.togglePauseIntent()
                },
                onToggleClickZoomMode: { [weak self] in
                    self?.toggleClickZoomModeIntent()
                },
                onCameraLayoutChanged: { [weak self] frame, shape in
                    self?.updateDefaultCameraLayout(frame: frame, shape: shape)
                }
            )
            activeScreenRecordingURL = try await captureService.startDisplayRecording(
                includeAppWindows: recordingPreferences.includeAppInterface,
                microphoneEnabled: recordingPreferences.microphoneEnabled && permissionSnapshot.microphoneGranted,
                microphoneNoiseReductionEnabled: microphoneNoiseReductionEnabledForRecording,
                microphoneDeviceID: recordingPreferences.microphoneDeviceID,
                region: region,
                directoryPath: recordingPreferences.recordingDirectoryPath
            )
            let startedAt = Date()
            recordingStartedAt = startedAt
            activeCameraRecordingOffset = cameraRecordingStartedAt.map { startedAt.timeIntervalSince($0) } ?? 0
            activeMicrophoneRecordingOffset = microphoneRecordingStartedAt.map { startedAt.timeIntervalSince($0) } ?? 0
            overlayService.alignRecordingClock(to: startedAt)
            pauseStartedAt = nil
            pausedRanges = []
            isPaused = false
            overlayService.setPaused(false)
            isStartingRecording = false
            isRecording = true
            lastErrorMessage = startupWarnings.isEmpty ? nil : startupWarnings.joined(separator: "\n")
            statusMessage = startupWarnings.isEmpty ? tr("录制中：顶部快捷栏可暂停或结束录制", "Recording — use the floating bar to pause or stop") : tr("录制中：部分设备已自动降级", "Recording — some devices were skipped")
            if stopRequestedDuringStartup {
                stopRequestedDuringStartup = false
                await stopRecording()
                return
            }
            await captureService.waitForFirstScreenFrame()
            guard isRecording, !isStoppingRecording, recordingStartedAt == startedAt else { return }
            overlayService.prewarmZoomPreview()
        } catch {
            if captureService.isRecording {
                try? await captureService.stopDisplayRecording()
            }
            if cameraCaptureService.hasActiveRecording {
                try? await cameraCaptureService.stopRecording()
            }
            if microphoneCaptureService.hasActiveRecording {
                try? microphoneCaptureService.stopRecording()
            }
            deleteUnusedSidecarRecordings()
            overlayService.endRecording()
            AppWindowUtility.restoreMainWindows()
            activeScreenRecordingURL = nil
            activeCameraRecordingURL = nil
            activeMicrophoneRecordingURL = nil
            activeRecordingPreferences = nil
            activeCameraRecordingOffset = 0
            activeMicrophoneRecordingOffset = 0
            recordingStartedAt = nil
            pauseStartedAt = nil
            pausedRanges = []
            isPaused = false
            isStartingRecording = false
            stopRequestedDuringStartup = false
            lastErrorMessage = error.localizedDescription
            statusMessage = tr("启动录制失败：", "Could not start recording: ") + error.localizedDescription
            isRecording = false
            activeCaptureMode = nil
        }
    }

    private func stopRecording() async {
        guard !isStoppingRecording else { return }

        isStoppingRecording = true
        // Finalizing the movie can take seconds; the bar has to say so, or the stop
        // button reads as broken and gets pressed again.
        overlayService.setFinishing(true)
        statusMessage = tr("正在停止录制...", "Stopping the recording…")
        defer {
            isStoppingRecording = false
        }

        if activeCaptureMode == .camera {
            await stopCameraRecording()
            return
        }

        do {
            closeActivePauseIfNeeded()
            try await captureService.stopDisplayRecording()
            var stopWarnings: [String] = []
            var noExportableSegmentMessage: String?
            let projectPreferences = activeRecordingPreferences ?? preferences
            if cameraCaptureService.hasActiveRecording {
                do {
                    try await cameraCaptureService.stopRecording()
                } catch {
                    activeCameraRecordingURL = nil
                    stopWarnings.append(tr("摄像头视频保存失败，已保留屏幕录制：", "The camera video could not be saved; the screen recording was kept: ") + error.localizedDescription)
                }
            }
            if microphoneCaptureService.hasActiveRecording {
                do {
                    try microphoneCaptureService.stopRecording()
                    if let microphoneWriteWarning = microphoneCaptureService.lastWriteFailureMessage {
                        stopWarnings.append(microphoneWriteWarning)
                    }
                } catch {
                    activeMicrophoneRecordingURL = nil
                    stopWarnings.append(tr("降噪麦克风音轨保存失败，已保留屏幕录制：", "The noise-reduced audio could not be saved; the screen recording was kept: ") + error.localizedDescription)
                }
            }

            let stoppedScreenURL = activeScreenRecordingURL
            if let screenURL = stoppedScreenURL {
                let measuredDuration = await videoDuration(for: screenURL)
                let fallbackDuration = Date().timeIntervalSince(recordingStartedAt ?? Date())
                let duration = max(0.1, measuredDuration ?? fallbackDuration)
                let timeline = timelineExcludingPausedRanges(duration: duration)
                if timeline.segments.isEmpty {
                    noExportableSegmentMessage = tr("录制内容全部处于暂停状态，未生成剪辑项目。原始录屏已保存：", "The whole recording was paused, so no project was created. The raw screen recording was kept: ") + screenURL.path
                    deleteUnusedSidecarRecordings()
                } else {
                    let project = RecordingProject(
                        screenRecordingURL: screenURL,
                        cameraRecordingURL: activeCameraRecordingURL,
                        microphoneRecordingURL: activeMicrophoneRecordingURL,
                        cameraRecordingOffset: activeCameraRecordingOffset,
                        microphoneRecordingOffset: activeMicrophoneRecordingOffset,
                        sourceDuration: duration,
                        preferences: projectPreferences,
                        events: overlayService.events,
                        timeline: timeline
                    )
                    recentProjects.insert(project, at: 0)
                    recentProjects = Array(recentProjects.prefix(Self.recentProjectLimit))
                    selectedProjectID = project.id
                }
            }

            activeScreenRecordingURL = nil
            activeCameraRecordingURL = nil
            activeMicrophoneRecordingURL = nil
            activeRecordingPreferences = nil
            activeCameraRecordingOffset = 0
            activeMicrophoneRecordingOffset = 0
            recordingStartedAt = nil
            pauseStartedAt = nil
            pausedRanges = []
            overlayService.endRecording()
            isRecording = false
            isPaused = false
            activeCaptureMode = nil
            let messages = stopWarnings + [noExportableSegmentMessage].compactMap { $0 }
            lastErrorMessage = messages.isEmpty ? nil : messages.joined(separator: "\n")
            if noExportableSegmentMessage != nil {
                statusMessage = tr("录制已停止，没有可导出的片段", "Recording stopped — nothing to export")
            } else {
                statusMessage = stopWarnings.isEmpty ? tr("录制已停止，可以进入剪辑和导出", "Recording stopped — ready to edit and export") : tr("录制已停止，部分附加轨道已跳过", "Recording stopped — some extra tracks were skipped")
            }
            // The main window was minimized when recording started. Popping it back up
            // would yank focus away from whatever the user moved on to, so it stays put
            // unless they asked for it; the menu bar icon reopens it and shows the
            // result. Failure paths below still restore it, because there the user has
            // an error to read.
            if preferences.openMainWindowAfterRecording {
                AppWindowUtility.restoreMainWindows()
            } else if let stoppedScreenURL {
                captureToast.show(
                    title: noExportableSegmentMessage == nil ? tr("录屏已保存", "Recording saved") : tr("原始录屏已保存", "Raw recording saved"),
                    detail: stoppedScreenURL.lastPathComponent,
                    revealing: stoppedScreenURL
                )
            }
        } catch {
            if cameraCaptureService.hasActiveRecording {
                try? await cameraCaptureService.stopRecording()
            }
            if microphoneCaptureService.hasActiveRecording {
                try? microphoneCaptureService.stopRecording()
            }
            // Keep all available source tracks if the system could not confirm the movie.
            let recoveryURLs = [activeScreenRecordingURL, activeCameraRecordingURL, activeMicrophoneRecordingURL]
                .compactMap { $0 }.filter { FileManager.default.fileExists(atPath: $0.path) }
            activeScreenRecordingURL = nil
            activeCameraRecordingURL = nil
            activeMicrophoneRecordingURL = nil
            activeRecordingPreferences = nil
            activeCameraRecordingOffset = 0
            activeMicrophoneRecordingOffset = 0
            recordingStartedAt = nil
            pauseStartedAt = nil
            pausedRanges = []
            overlayService.endRecording()
            isRecording = false
            isPaused = false
            activeCaptureMode = nil
            AppWindowUtility.restoreMainWindows()
            lastErrorMessage = error.localizedDescription
            if !recoveryURLs.isEmpty {
                lastErrorMessage = error.localizedDescription + tr("\n可检查以下原始文件：\n", "\nAvailable source files:\n")
                    + recoveryURLs.map(\.path).joined(separator: "\n")
            }
            statusMessage = tr("停止录制失败：", "Could not stop recording: ") + error.localizedDescription
        }
    }

    func togglePauseIntent() {
        guard isRecording, !isStoppingRecording else { return }

        if isPaused {
            closeActivePauseIfNeeded()
            isPaused = false
            overlayService.setPaused(false)
            statusMessage = tr("已继续录制", "Recording resumed")
        } else {
            pauseStartedAt = currentRecordingTime
            isPaused = true
            overlayService.setPaused(true)
            statusMessage = tr("录制已暂停，导出会自动跳过暂停段", "Paused — the export skips paused stretches")
        }
    }

    func toggleClickZoomModeIntent() {
        guard isRecording, !isStoppingRecording else { return }
        guard !isPaused else {
            overlayService.toggleClickZoomMode()
            statusMessage = tr("录制已暂停，继续后可使用鼠标放大", "Paused — resume to use mouse zoom")
            return
        }

        overlayService.toggleClickZoomMode()
        statusMessage = overlayService.zoomClickModeEnabled
            ? tr("鼠标放大已开启，按住鼠标左键即可放大重点区域", "Mouse zoom on — hold the left button to magnify")
            : tr("鼠标放大已关闭", "Mouse zoom off")
    }

    // MARK: - Camera-only takes

    /// Opens the camera studio: a big live picture of exactly what a camera-only take
    /// records, with the devices, background and retouch beside it. The take itself is
    /// started from there, once the presenter has seen themselves.
    func openCameraStudioIntent() {
        guard activeCaptureMode != .screen else {
            statusMessage = tr("正在录屏，结束后再用摄像头模式", "A screen recording is running — finish it before using camera mode")
            return
        }
        guard !isPreparingRegionSelection, !isSelectingRegion, !isPreparingScreenshot, !isSelectingScreenshot else {
            statusMessage = tr("请先完成或取消当前的区域选择或截图", "Finish or cancel the current selection or screenshot first")
            return
        }
        cameraStudioController.show()
        guard !isCameraStudioOpen else { return }
        isCameraStudioOpen = true
        lastCameraTakeProjectID = nil
        activateCameraStudioPreview()
    }

    /// Asks for the camera (and microphone) and, once allowed, keeps the studio's
    /// picture and level meter live. The studio's "allow" button retries through here.
    func activateCameraStudioPreview() {
        Task {
            permissionSnapshot = await PermissionService.requestMediaAccess(
                cameraEnabled: true,
                microphoneEnabled: preferences.microphoneEnabled
            )
            guard isCameraStudioOpen else { return }
            guard permissionSnapshot.cameraGranted else {
                statusMessage = tr("摄像头未授权，摄像头模式无法使用", "Camera access is off — camera mode needs it")
                lastErrorMessage = tr(
                    "请在 系统设置 → 隐私与安全性 → 摄像头 中允许「简录」，然后回到这个窗口。",
                    "Allow JianLu in System Settings › Privacy & Security › Camera, then come back to this window."
                )
                return
            }
            cameraCaptureService.setPreviewPinned(true)
            syncStudioMicrophoneMonitoring()
            if activeCaptureMode == nil {
                statusMessage = tr("摄像头模式：确认画面和声音后点「开始录制」", "Camera mode — check your picture and sound, then press Record")
            }
        }
    }

    /// Called when the studio window closes. A running take ends and is kept — closing
    /// a window must never throw footage away.
    func cameraStudioDidClose() {
        isCameraStudioOpen = false
        if activeCaptureMode == .camera, isRecording || isStartingRecording {
            toggleRecordingIntent()
        }
        cameraCaptureService.setMicrophoneMonitoring(false, preferredID: nil)
        cameraCaptureService.setPreviewPinned(false)
    }

    /// The studio's record button: starts a camera take, or stops the one running.
    func toggleCameraTakeIntent() {
        if activeCaptureMode == .camera {
            toggleRecordingIntent()
            return
        }
        guard activeCaptureMode == nil, !isStartingRecording, !isStoppingRecording else { return }
        // Claimed before the task runs, so a double click cannot start two takes.
        isStartingRecording = true
        activeCaptureMode = .camera
        stopRequestedDuringStartup = false
        Task {
            await startCameraRecording()
        }
    }

    /// The main window's camera button: stops a running camera take, otherwise opens
    /// the studio, where takes are started while looking at the picture.
    func cameraModeButtonIntent() {
        if activeCaptureMode == .camera {
            toggleRecordingIntent()
        } else {
            openCameraStudioIntent()
        }
    }

    func openProjectInEditor(_ id: UUID) {
        selectProject(id)
        AppWindowUtility.restoreOrCreateMainWindow()
    }

    func openCameraPrivacySettings() {
        PermissionService.openCameraSettings()
    }

    /// How much of the running camera take will end up in the movie: wall time minus
    /// the paused stretches the export skips.
    var cameraTakeElapsed: TimeInterval {
        guard isRecording, activeCaptureMode == .camera else { return 0 }
        let closedPauses = pausedRanges.reduce(0) { $0 + ($1.end - $1.start) }
        let openPause = pauseStartedAt.map { max(0, currentRecordingTime - $0) } ?? 0
        return max(0, currentRecordingTime - closedPauses - openPause)
    }

    /// Keeps the studio's level meter on the microphone the next take will use.
    private func syncStudioMicrophoneMonitoring() {
        let wantsMeter = isCameraStudioOpen
            && preferences.microphoneEnabled
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        cameraCaptureService.setMicrophoneMonitoring(wantsMeter, preferredID: preferences.microphoneDeviceID)
    }

    /// A camera-only take. No screen capture and no Screen Recording permission: the
    /// processed camera movie is the picture. Its sound goes into that same movie on
    /// the camera session's clock, unless noise reduction is on — then the
    /// voice-processing path records a separate track, lined up on capture host time
    /// when the take stops.
    private func startCameraRecording() async {
        isStartingRecording = true
        activeCaptureMode = .camera
        lastCameraTakeProjectID = nil
        statusMessage = tr("正在启动摄像头录制...", "Starting the camera recording…")

        permissionSnapshot = await PermissionService.requestMediaAccess(
            cameraEnabled: true,
            microphoneEnabled: preferences.microphoneEnabled
        )
        let recordingPreferences = preferences
        var actualRecordingPreferences = recordingPreferences
        var startupWarnings: [String] = []
        var recordsMicrophone = recordingPreferences.microphoneEnabled

        switch RecordingPermissionGate.cameraRecordingDecision(
            for: permissionSnapshot.recordingState,
            microphoneEnabled: recordsMicrophone
        ) {
        case .allowed:
            break
        case .needsCameraPermission:
            isStartingRecording = false
            activeCaptureMode = nil
            stopRequestedDuringStartup = false
            statusMessage = tr("摄像头未授权，无法开始摄像头录制", "Camera access is off — the camera take cannot start")
            lastErrorMessage = tr(
                "请在 系统设置 → 隐私与安全性 → 摄像头 中允许「简录」。",
                "Allow JianLu in System Settings › Privacy & Security › Camera."
            )
            return
        case .recordsWithoutMicrophone:
            recordsMicrophone = false
            actualRecordingPreferences.microphoneEnabled = false
            startupWarnings.append(tr("麦克风未授权，本次只录画面。可在系统设置 → 隐私与安全性 → 麦克风 授权后重新录制。", "Microphone access denied — recording picture only. Grant it in System Settings › Privacy & Security › Microphone and record again."))
        }

        activeRecordingPreferences = actualRecordingPreferences
        activeCameraRecordingOffset = 0
        activeMicrophoneRecordingOffset = 0
        var microphoneStartedAt: Date?
        var recordsMicrophoneInCameraMovie = false

        if recordsMicrophone {
            if recordingPreferences.microphoneNoiseReductionEnabled {
                do {
                    activeMicrophoneRecordingURL = try microphoneCaptureService.startRecording(preferences: recordingPreferences)
                    microphoneStartedAt = Date()
                    startupWarnings.append(contentsOf: microphoneCaptureService.startupWarnings)
                } catch {
                    activeMicrophoneRecordingURL = nil
                    actualRecordingPreferences.microphoneNoiseReductionEnabled = false
                    recordsMicrophoneInCameraMovie = true
                    startupWarnings.append(contentsOf: microphoneCaptureService.startupWarnings)
                    startupWarnings.append(tr("麦克风降噪不可用，已改用普通麦克风录制：", "Noise reduction unavailable — recording with the plain microphone: ") + error.localizedDescription)
                }
            } else {
                recordsMicrophoneInCameraMovie = true
            }
            if recordsMicrophoneInCameraMovie,
               !MediaDeviceCatalog.isAvailable(preferredID: recordingPreferences.microphoneDeviceID, mediaType: .audio) {
                startupWarnings.append(tr("所选麦克风已断开，本次改用系统默认麦克风。", "The selected microphone is disconnected — recording with the system default microphone instead."))
            }
        }
        if !MediaDeviceCatalog.isAvailable(preferredID: recordingPreferences.cameraDeviceID, mediaType: .video) {
            startupWarnings.append(tr("所选摄像头已断开，本次改用系统默认摄像头。", "The selected camera is disconnected — recording with the system default camera instead."))
        }

        do {
            let cameraURL = try await cameraCaptureService.startRecording(
                preferences: recordingPreferences,
                recordsMicrophone: recordsMicrophoneInCameraMovie
            )
            startupWarnings.append(contentsOf: cameraCaptureService.startupWarnings)
            if recordsMicrophoneInCameraMovie && !cameraCaptureService.isRecordingMicrophone {
                actualRecordingPreferences.microphoneEnabled = false
            }
            // The camera movie is the whole picture, so it takes the slot the timeline
            // cuts; there is no separate camera track to overlay.
            activeScreenRecordingURL = cameraURL
            activeCameraRecordingURL = nil
            let startedAt = Date()
            recordingStartedAt = startedAt
            activeMicrophoneRecordingOffset = microphoneStartedAt.map { startedAt.timeIntervalSince($0) } ?? 0
            activeRecordingPreferences = actualRecordingPreferences
            pauseStartedAt = nil
            pausedRanges = []
            isPaused = false
            isStartingRecording = false
            isRecording = true
            lastErrorMessage = startupWarnings.isEmpty ? nil : startupWarnings.joined(separator: "\n")
            statusMessage = startupWarnings.isEmpty
                ? tr("摄像头录制中", "Recording the camera")
                : tr("摄像头录制中：部分设备已自动降级", "Recording the camera — some devices were skipped")
            if stopRequestedDuringStartup {
                stopRequestedDuringStartup = false
                await stopRecording()
            }
        } catch {
            if microphoneCaptureService.hasActiveRecording {
                try? microphoneCaptureService.stopRecording()
            }
            deleteUnusedSidecarRecordings()
            finishCameraTake()
            isStartingRecording = false
            stopRequestedDuringStartup = false
            lastErrorMessage = error.localizedDescription
            statusMessage = tr("启动摄像头录制失败：", "Could not start the camera recording: ") + error.localizedDescription
        }
    }

    private func stopCameraRecording() async {
        closeActivePauseIfNeeded()
        let projectPreferences = activeRecordingPreferences ?? preferences
        let startedAt = recordingStartedAt
        var stopWarnings: [String] = []
        var noExportableSegmentMessage: String?
        var savedProject: RecordingProject?

        do {
            try await cameraCaptureService.stopRecording()
        } catch {
            // The picture is the take; without it there is nothing left to keep.
            if microphoneCaptureService.hasActiveRecording {
                try? microphoneCaptureService.stopRecording()
            }
            deleteUnusedSidecarRecordings()
            finishCameraTake()
            lastErrorMessage = tr("摄像头视频保存失败：", "The camera video could not be saved: ") + error.localizedDescription
            statusMessage = tr("摄像头录制失败", "The camera take failed")
            syncStudioMicrophoneMonitoring()
            return
        }

        var microphoneOffset = activeMicrophoneRecordingOffset
        if microphoneCaptureService.hasActiveRecording {
            do {
                try microphoneCaptureService.stopRecording()
                if let microphoneWriteWarning = microphoneCaptureService.lastWriteFailureMessage {
                    stopWarnings.append(microphoneWriteWarning)
                }
                // Line the separate voice track up on when its first sound and the first
                // frame were actually captured, not on when the start calls returned.
                if let frameTime = cameraCaptureService.lastFirstFrameHostTime,
                   let soundTime = microphoneCaptureService.lastFirstBufferHostTime {
                    microphoneOffset = frameTime - soundTime
                }
            } catch {
                activeMicrophoneRecordingURL = nil
                stopWarnings.append(tr("降噪麦克风音轨保存失败，已保留画面：", "The noise-reduced audio could not be saved; the picture was kept: ") + error.localizedDescription)
            }
        }

        if let cameraURL = activeScreenRecordingURL {
            let measuredDuration = await videoDuration(for: cameraURL)
            let fallbackDuration = Date().timeIntervalSince(startedAt ?? Date())
            let duration = max(0.1, measuredDuration ?? fallbackDuration)
            let timeline = timelineExcludingPausedRanges(duration: duration)
            if timeline.segments.isEmpty {
                noExportableSegmentMessage = tr("录制内容全部处于暂停状态，未生成剪辑项目。原始摄像头视频已保存：", "The whole take was paused, so no project was created. The raw camera video was kept: ") + cameraURL.path
                deleteUnusedSidecarRecordings()
            } else {
                let project = RecordingProject(
                    screenRecordingURL: cameraURL,
                    cameraRecordingURL: nil,
                    microphoneRecordingURL: activeMicrophoneRecordingURL,
                    microphoneRecordingOffset: microphoneOffset,
                    sourceDuration: duration,
                    preferences: projectPreferences,
                    events: [],
                    timeline: timeline,
                    captureMode: .camera
                )
                recentProjects.insert(project, at: 0)
                recentProjects = Array(recentProjects.prefix(Self.recentProjectLimit))
                selectedProjectID = project.id
                savedProject = project
            }
        }

        finishCameraTake()
        lastCameraTakeProjectID = savedProject?.id
        let messages = stopWarnings + [noExportableSegmentMessage].compactMap { $0 }
        lastErrorMessage = messages.isEmpty ? nil : messages.joined(separator: "\n")
        if noExportableSegmentMessage != nil {
            statusMessage = tr("摄像头录制已停止，没有可导出的片段", "Camera take stopped — nothing to export")
        } else {
            statusMessage = stopWarnings.isEmpty
                ? tr("摄像头录制已保存，可在主窗口剪辑和导出", "Camera take saved — edit and export it in the main window")
                : tr("摄像头录制已保存，部分附加轨道已跳过", "Camera take saved — some extra tracks were skipped")
        }
        // Like screen takes, never pull the main window forward. With the studio still
        // open its button offers the editor; with it closed, a toast confirms the save.
        if !isCameraStudioOpen, let savedProject {
            captureToast.show(
                title: tr("摄像头录制已保存", "Camera take saved"),
                detail: savedProject.screenRecordingURL.lastPathComponent,
                revealing: savedProject.screenRecordingURL
            )
        }
        syncStudioMicrophoneMonitoring()
    }

    /// Clears every piece of per-take state a camera take owns.
    private func finishCameraTake() {
        activeScreenRecordingURL = nil
        activeCameraRecordingURL = nil
        activeMicrophoneRecordingURL = nil
        activeRecordingPreferences = nil
        activeCameraRecordingOffset = 0
        activeMicrophoneRecordingOffset = 0
        recordingStartedAt = nil
        pauseStartedAt = nil
        pausedRanges = []
        isRecording = false
        isPaused = false
        activeCaptureMode = nil
        overlayService.setFinishing(false)
    }

    func setCameraBackgroundMode(_ mode: CameraBackgroundMode) {
        preferences.setCameraBackgroundMode(mode, replacement: lastCameraBackgroundReplacement)
    }

    /// Pick a background picture. The file is copied into the app's support folder so a
    /// later export still finds it even if the original is moved, renamed or deleted.
    func chooseCameraBackgroundImage() {
        let panel = NSOpenPanel()
        panel.title = tr("选择背景图片", "Choose a background image")
        panel.prompt = tr("使用这张图片", "Use image")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let stored = try storeCameraBackgroundImage(from: url)
            preferences.cameraBackgroundImagePath = stored.path
            preferences.cameraBackgroundStyle = .custom
            statusMessage = tr("已设置自定义背景：", "Custom background set: ") + url.lastPathComponent
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = tr("无法读取这张背景图片：", "Could not read that background image: ") + error.localizedDescription
        }
    }

    func clearCameraBackgroundImage() {
        preferences.cameraBackgroundImagePath = nil
        if preferences.cameraBackgroundStyle == .custom {
            preferences.cameraBackgroundStyle = .original
        }
    }

    var cameraBackgroundImageName: String? {
        guard let path = preferences.cameraBackgroundImagePath, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func storeCameraBackgroundImage(from url: URL) throws -> URL {
        let directory = AppState.cameraBackgroundsDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(url.pathExtension.isEmpty ? "png" : url.pathExtension)
        let data = try Data(contentsOf: url)
        try data.write(to: destination)
        // Only the picture in use is kept; older picks are disposable copies.
        if let previous = preferences.cameraBackgroundImagePath,
           previous.hasPrefix(directory.path) {
            try? FileManager.default.removeItem(atPath: previous)
        }
        return destination
    }

    private static var cameraBackgroundsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("简录", isDirectory: true)
            .appendingPathComponent("CameraBackgrounds", isDirectory: true)
    }

    func chooseRecordingDirectory() {
        let panel = NSOpenPanel()
        panel.title = tr("选择默认保存目录", "Choose where recordings are saved")
        panel.prompt = tr("使用此目录", "Use this folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = RecordingFileStore.recordingsDirectory(path: preferences.recordingDirectoryPath)

        guard panel.runModal() == .OK, let url = panel.url else { return }
        preferences.recordingDirectoryPath = url.path
        statusMessage = tr("默认保存目录已更新", "Save location updated")
    }

    func openRecordingDirectory() {
        let directory = RecordingFileStore.recordingsDirectory(path: preferences.recordingDirectoryPath)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    var recordingDirectoryDisplayPath: String {
        RecordingFileStore.recordingsDirectory(path: preferences.recordingDirectoryPath).path
    }

    private func closeActivePauseIfNeeded() {
        guard let pauseStartedAt else { return }
        let end = max(pauseStartedAt, currentRecordingTime)
        pausedRanges.append((pauseStartedAt, end))
        self.pauseStartedAt = nil
    }

    private func timelineExcludingPausedRanges(duration: TimeInterval) -> EditTimeline {
        EditTimeline.excluding(
            sourceDuration: duration,
            ranges: pausedRanges.map { EditSegment(sourceStart: $0.start, sourceEnd: $0.end) }
        )
    }

    private func videoDuration(for url: URL) async -> TimeInterval? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds,
              duration.isFinite,
              duration > 0 else {
            return nil
        }
        return duration
    }

    private func deleteUnusedSidecarRecordings() {
        if let activeCameraRecordingURL {
            try? FileManager.default.removeItem(at: activeCameraRecordingURL)
        }
        if let activeMicrophoneRecordingURL {
            try? FileManager.default.removeItem(at: activeMicrophoneRecordingURL)
        }
    }

    private func handleHotkey(_ action: HotkeyAction) {
        if activeCaptureMode == .camera, action.drivesScreenOverlay {
            return
        }
        switch action {
        case .takeScreenshot:
            takeScreenshotIntent()
        case .takeFullScreenshot:
            takeFullScreenshotIntent()
        case .toggleRecording:
            toggleRecordingIntent()
        case .beginHoldZoom:
            guard isRecording else { return }
            guard !isPaused else {
                statusMessage = tr("录制已暂停，继续后可使用缩放", "Paused — resume to use zoom")
                return
            }
            overlayService.beginHoldZoom()
            statusMessage = tr("按住缩放：可直接放大，也可按住后点击鼠标触发", "Hold to zoom — magnifies right away, or hold and click")
        case .endHoldZoom:
            guard isRecording else { return }
            overlayService.endHoldZoom()
            statusMessage = tr("缩放已恢复", "Zoom released")
        case .zoomIn:
            overlayService.adjustZoom(by: 0.2)
            statusMessage = tr("临时缩放倍率 ", "Zoom level ") + String(format: "%.1f", overlayService.zoomMagnification) + "x"
        case .zoomOut:
            overlayService.adjustZoom(by: -0.2)
            statusMessage = tr("临时缩放倍率 ", "Zoom level ") + String(format: "%.1f", overlayService.zoomMagnification) + "x"
        case .selectTool(let tool):
            overlayService.selectTool(tool)
            if overlayService.selectedTool == nil {
                statusMessage = tr("标注工具已关闭，鼠标会穿透到其他软件", "Annotation tools off — clicks pass through again")
            } else {
                statusMessage = tr("标注工具：", "Tool: ") + tool.displayName + tr("，再次选择可关闭", " — pick it again to turn it off")
            }
        case .undo:
            guard !isPaused else {
                statusMessage = tr("录制已暂停，继续后再撤销标注", "Paused — resume to undo annotations")
                return
            }
            overlayService.undoLastAnnotation()
            statusMessage = tr("已撤销上一笔标注", "Undid the last stroke")
        case .clearAnnotations:
            guard !isPaused else {
                statusMessage = tr("录制已暂停，继续后再清除标注", "Paused — resume to clear annotations")
                return
            }
            overlayService.clearAllAnnotations()
            statusMessage = tr("已清除全部标注", "All annotations cleared")
        case .toggleCamera:
            toggleCameraIntent()
        case .toggleCameraShape:
            overlayService.toggleCameraShape()
            statusMessage = tr("摄像头形状：", "Bubble shape: ") + overlayService.cameraShape.displayName
        }
    }

    private var currentRecordingTime: TimeInterval {
        guard let recordingStartedAt else { return 0 }
        return Date().timeIntervalSince(recordingStartedAt)
    }

    var selectedProject: RecordingProject? {
        guard let selectedProjectID else { return recentProjects.first }
        return recentProjects.first { $0.id == selectedProjectID } ?? recentProjects.first
    }

    func selectProject(_ id: UUID) {
        if let previous = selectedProjectID, previous != id {
            cancelRenderedPreview(for: previous)
        }
        selectedProjectID = id
    }

    /// Drops a finished recording from the library and moves everything it owns to the
    /// Trash. Trash, not `removeItem`: a recording cannot be re-shot, so a misclick has
    /// to stay recoverable from Finder. Exported movies are the user's own output and
    /// are deliberately left alone.
    func deleteProject(_ id: UUID) {
        guard let index = recentProjects.firstIndex(where: { $0.id == id }) else { return }
        guard activeExportProjectID != id else {
            statusMessage = tr("这段录制正在导出，取消或等它结束后再删除", "This recording is exporting — cancel or wait for it, then delete")
            return
        }

        let project = recentProjects[index]
        cancelRenderedPreview(for: id)
        let generatedPreviewURL = renderedPreviewURLs[id]
        renderedPreviewURLs[id] = nil
        renderedPreviewMessages[id] = nil
        exportMessages[id] = nil

        var trashTargets = [project.screenRecordingURL]
        trashTargets.append(contentsOf: [project.cameraRecordingURL, project.microphoneRecordingURL].compactMap { $0 })
        if let generatedPreviewURL, generatedPreviewURL.lastPathComponent.hasPrefix("preview-") {
            trashTargets.append(generatedPreviewURL)
        }

        var failedNames: [String] = []
        for url in trashTargets where FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            } catch {
                failedNames.append(url.lastPathComponent)
            }
        }

        recentProjects.remove(at: index)
        if selectedProjectID == id {
            selectedProjectID = recentProjects.first?.id
        }

        if failedNames.isEmpty {
            statusMessage = tr("已移到废纸篓：", "Moved to Trash: ") + project.screenRecordingURL.lastPathComponent
        } else {
            statusMessage = tr("已从列表移除，但这些文件没能移到废纸篓：", "Removed from the list, but these files could not be moved to the Trash: ")
                + failedNames.joined(separator: "、")
            lastErrorMessage = statusMessage
        }
    }

    func splitProject(_ id: UUID, atExportTime exportTime: TimeInterval) {
        guard !isExporting else {
            statusMessage = tr("正在导出，完成后再剪辑", "Exporting — edit again when it finishes")
            return
        }
        guard let index = recentProjects.firstIndex(where: { $0.id == id }) else { return }
        guard recentProjects[index].timeline.canSplit(atExportTime: exportTime) else {
            statusMessage = tr("请选择片段中间位置再分割", "Pick a spot inside a clip to split it")
            return
        }
        guard let sourceTime = recentProjects[index].timeline.sourceTime(forExportTime: exportTime) else {
            return
        }

        let previous = recentProjects[index].timeline
        if recentProjects[index].timeline.split(at: sourceTime) {
            editHistories[id, default: TimelineEditHistory()].record(previous)
            didChangeTimeline(id)
            statusMessage = tr("已分割于 ", "Split at ") + Duration.seconds(exportTime).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 1)))
        }
    }

    func deleteSegment(_ segmentID: UUID, in projectID: UUID) {
        guard !isExporting else {
            statusMessage = tr("正在导出，完成后再剪辑", "Exporting — edit again when it finishes")
            return
        }
        guard let index = recentProjects.firstIndex(where: { $0.id == projectID }),
              recentProjects[index].timeline.segments.count > 1 else {
            statusMessage = tr("至少保留一个片段", "Keep at least one clip")
            return
        }

        let previous = recentProjects[index].timeline
        if recentProjects[index].timeline.deleteSegment(id: segmentID) {
            editHistories[projectID, default: TimelineEditHistory()].record(previous)
            didChangeTimeline(projectID)
            statusMessage = tr("已删除选中片段", "Clip deleted")
        } else {
            statusMessage = tr("请选择要删除的片段", "Select a clip to delete")
        }
    }

    private func didChangeTimeline(_ id: UUID) {
        exportMessages[id] = nil
        invalidatePreview(for: id)
    }

    func canUndoEdit(_ id: UUID) -> Bool { !isExporting && editHistories[id]?.canUndo == true }
    func canRedoEdit(_ id: UUID) -> Bool { !isExporting && editHistories[id]?.canRedo == true }

    func restoreTimeline(_ id: UUID, redo: Bool = false) {
        guard !isExporting, let index = recentProjects.firstIndex(where: { $0.id == id }) else { return }
        let current = recentProjects[index].timeline
        let restored = redo ? editHistories[id]?.redo(current: current) : editHistories[id]?.undo(current: current)
        guard let restored else { return }
        recentProjects[index].timeline = restored
        didChangeTimeline(id)
        statusMessage = redo ? tr("已重做剪辑", "Edit redone") : tr("已撤销剪辑", "Edit undone")
    }

    func exportProject(_ id: UUID) {
        guard !isExporting else {
            statusMessage = tr("已有导出任务正在进行", "An export is already running")
            return
        }
        guard let project = recentProjects.first(where: { $0.id == id }) else { return }
        cancelRenderedPreview(for: id)
        isExporting = true
        activeExportProjectID = id
        exportProgress = 0
        isCancellingExport = false
        exportMessages[id] = tr("正在导出...", "Exporting…")
        exportTask = Task {
            defer {
                exportTask = nil
                exportProgress = 0
                isCancellingExport = false
                activeExportProjectID = nil
                isExporting = false
            }
            do {
                let outputURL = try await ExportService.export(project: project) { progress in
                    guard !self.isCancellingExport else { return }
                    self.exportProgress = progress
                    self.exportMessages[id] = tr("正在导出 ", "Exporting ") + "\(Int(progress * 100))%…"
                }
                if recentProjects.first(where: { $0.id == id }) == project {
                    deleteGeneratedPreviewIfNeeded(renderedPreviewURLs[id])
                    renderedPreviewURLs[id] = outputURL
                    renderedPreviewMessages[id] = tr("导出完成，下面播放的是最新成片。", "Export finished — the player below shows the final video.")
                    exportMessages[id] = tr("导出完成：", "Exported to: ") + outputURL.path
                    statusMessage = tr("导出完成", "Export finished")
                } else {
                    exportMessages[id] = tr("旧版本导出完成：", "Exported an older version to: ") + outputURL.path + tr("。当前剪辑已修改，请重新导出最新版。", ". The edit has changed since — export again for the latest version.")
                    statusMessage = tr("旧版本导出完成", "Exported an older version")
                }
            } catch {
                if isCancellingExport {
                    exportMessages[id] = tr("已取消导出", "Export cancelled")
                    statusMessage = tr("已取消导出", "Export cancelled")
                } else {
                    exportMessages[id] = error.localizedDescription
                    statusMessage = tr("导出失败", "Export failed")
                }
            }
        }
    }

    func cancelExportIntent(for id: UUID) {
        guard isExporting, activeExportProjectID == id else { return }
        isCancellingExport = true
        exportMessages[id] = tr("正在取消导出...", "Cancelling the export…")
        statusMessage = tr("正在取消导出", "Cancelling the export")
        exportTask?.cancel()
    }

    func exportMessage(for project: RecordingProject) -> String? {
        exportMessages[project.id]
    }

    func openCurrentVideo(for project: RecordingProject) {
        guard !isRenderingPreview(for: project) else { return }
        let url = previewURL(for: project)
        if FileManager.default.fileExists(atPath: url.path) && (url != project.screenRecordingURL || !project.needsRenderedPreview) {
            openVideoFile(url, for: project.id)
            return
        }
        renderForExternalPlayer(project)
    }

    private func openVideoFile(_ url: URL, for id: UUID) {
        if !NSWorkspace.shared.open(url) {
            renderedPreviewMessages[id] = tr("无法打开视频文件。", "Could not open the video file.")
        }
    }

    func previewURL(for project: RecordingProject) -> URL {
        renderedPreviewURLs[project.id] ?? project.screenRecordingURL
    }

    func previewMessage(for project: RecordingProject) -> String? {
        renderedPreviewMessages[project.id]
    }

    func isRenderingPreview(for project: RecordingProject) -> Bool {
        renderedPreviewTasks[project.id] != nil
    }

    private func invalidatePreview(for id: UUID) {
        cancelRenderedPreview(for: id)
        deleteGeneratedPreviewIfNeeded(renderedPreviewURLs[id])
        renderedPreviewURLs[id] = nil
        renderedPreviewMessages[id] = nil
    }

    private func renderForExternalPlayer(_ project: RecordingProject) {
        invalidatePreview(for: project.id)
        renderedPreviewMessages[project.id] = tr("正在为外部播放器准备视频…", "Preparing the video for the external player…")
        renderedPreviewTasks[project.id] = Task { [weak self] in
            guard let self else { return }
            do {
                let outputURL = try await ExportService.export(project: project, prefix: "preview", directory: FileManager.default.temporaryDirectory)
                if Task.isCancelled {
                    deleteGeneratedPreviewIfNeeded(outputURL)
                    return
                }
                renderedPreviewURLs[project.id] = outputURL
                renderedPreviewMessages[project.id] = nil
                if selectedProject?.id == project.id { openVideoFile(outputURL, for: project.id) }
                renderedPreviewTasks[project.id] = nil
            } catch {
                guard !Task.isCancelled else { return }
                renderedPreviewMessages[project.id] = tr("效果预览生成失败：", "Preview render failed: ") + error.localizedDescription + tr("。导出成片仍可手动重试。", ". You can still export manually.")
                renderedPreviewTasks[project.id] = nil
            }
        }
    }

    private func cancelRenderedPreview(for projectID: UUID) {
        guard renderedPreviewTasks[projectID] != nil else { return }
        renderedPreviewTasks[projectID]?.cancel()
        renderedPreviewTasks[projectID] = nil
        if renderedPreviewURLs[projectID] == nil {
            renderedPreviewMessages[projectID] = nil
        }
    }

    private func deleteGeneratedPreviewIfNeeded(_ url: URL?) {
        guard let url, url.lastPathComponent.hasPrefix("preview-") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func loadPreferences() -> RecordingPreferences {
        guard let data = UserDefaults.standard.data(forKey: preferencesKey),
              let preferences = try? JSONDecoder().decode(RecordingPreferences.self, from: data) else {
            return .defaults
        }
        return preferences
    }

    private static func savePreferences(_ preferences: RecordingPreferences) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        UserDefaults.standard.set(data, forKey: preferencesKey)
    }

    private static func loadRecentProjects() -> [RecordingProject] {
        (try? RecordingProjectLibrary.load(from: recentProjectsURL, limit: recentProjectLimit)) ?? []
    }

    private static func saveRecentProjects(_ projects: [RecordingProject]) {
        try? RecordingProjectLibrary.save(projects, to: recentProjectsURL, limit: recentProjectLimit)
    }

    private static var recentProjectsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("简录", isDirectory: true)
            .appendingPathComponent("projects.json")
    }
}

private extension HotkeyAction {
    /// Zoom, markup and bubble keys drive the screen recording's overlay. A camera take
    /// has none, so during one they would only print misleading status lines.
    var drivesScreenOverlay: Bool {
        switch self {
        case .takeScreenshot, .takeFullScreenshot, .toggleRecording:
            false
        default:
            true
        }
    }
}

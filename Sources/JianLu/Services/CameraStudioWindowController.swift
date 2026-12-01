import AppKit
import JianLuCore
import SwiftUI

/// The camera-only recording window.
///
/// An ordinary titled window rather than a panel: it is what the presenter looks at
/// while recording, so it moves, resizes and minimizes like any other window. Closing
/// it ends a running take and keeps what was recorded. It is not a main window, so
/// `AppWindowUtility` never mistakes it for one, and capture sessions stash and
/// restore it like the settings window.
@MainActor
final class CameraStudioWindowController: NSObject, NSWindowDelegate {
    private unowned let appState: AppState
    private var window: NSWindow?

    init(appState: AppState) {
        self.appState = appState
        super.init()
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        window.title = tr("摄像头录制", "Camera recording")
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        // Only ever reached from a click on 简录's own button or menu item, so taking
        // focus here is what the user asked for.
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        appState.cameraStudioDidClose()
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("com.local.JianLu.cameraStudio")
        window.contentView = NSHostingView(
            rootView: CameraStudioView(cameraService: appState.cameraCaptureService)
                .environmentObject(appState)
        )
        window.contentMinSize = NSSize(width: 900, height: 560)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("JianLuCameraStudio")
        return window
    }
}

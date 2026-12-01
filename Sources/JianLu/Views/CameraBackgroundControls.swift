import JianLuCore
import SwiftUI

/// The camera background as one decision: leave it alone, blur it, or replace it.
///
/// It used to be a style menu plus a separate blur row, and the blur row's 「关闭」 only
/// ever switched the blur off — a replaced background stayed replaced, and picking
/// 原始背景 still left the room blurred at the default 轻度. Nothing on screen meant
/// "background off". Shared by the camera studio and the Camera settings tab.
struct CameraBackgroundControls: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Picker(tr("背景", "Background"), selection: modeBinding) {
            ForEach(CameraBackgroundMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)

        switch appState.preferences.cameraBackgroundMode {
        case .off:
            EmptyView()
        case .blur:
            // "Off" lives in the switch above, so the amount only offers real amounts.
            Picker(tr("虚化程度", "Amount"), selection: $appState.preferences.cameraBackgroundBlur) {
                ForEach(CameraBackgroundBlur.allCases.filter { $0 != .off }, id: \.self) { blur in
                    Text(blur.displayName).tag(blur)
                }
            }
            .pickerStyle(.segmented)
        case .replace:
            Picker(tr("换成", "Replace with"), selection: $appState.preferences.cameraBackgroundStyle) {
                ForEach(CameraBackgroundStyle.replacements, id: \.self) { style in
                    Text(style.displayName).tag(style)
                }
            }
            if appState.preferences.cameraBackgroundStyle.usesCustomImage {
                LabeledContent(tr("图片", "Image")) {
                    HStack(spacing: 8) {
                        Text(appState.cameraBackgroundImageName ?? tr("尚未选择", "None chosen"))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button(tr("选择…", "Choose…")) {
                            appState.chooseCameraBackgroundImage()
                        }
                        if appState.cameraBackgroundImageName != nil {
                            Button(tr("移除", "Remove")) {
                                appState.clearCameraBackgroundImage()
                            }
                        }
                    }
                }
            }
            Picker(tr("背景虚化", "Blur"), selection: $appState.preferences.cameraBackgroundBlur) {
                ForEach(CameraBackgroundBlur.allCases, id: \.self) { blur in
                    Text(blur.displayName).tag(blur)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    private var modeBinding: Binding<CameraBackgroundMode> {
        Binding(
            get: { appState.preferences.cameraBackgroundMode },
            set: { appState.setCameraBackgroundMode($0) }
        )
    }
}

import Foundation

public struct RecordingPermissionState: Equatable, Sendable {
    public var screenRecordingGranted: Bool
    public var cameraGranted: Bool
    public var microphoneGranted: Bool

    public init(screenRecordingGranted: Bool, cameraGranted: Bool, microphoneGranted: Bool) {
        self.screenRecordingGranted = screenRecordingGranted
        self.cameraGranted = cameraGranted
        self.microphoneGranted = microphoneGranted
    }
}

public enum RecordingStartDecision: Equatable, Sendable {
    case allowed
    case needsScreenRecordingPermission
    case missingMediaPermissions([String])
}

/// A camera-only take never touches the screen, so it needs the camera instead of
/// Screen Recording. The microphone stays optional, exactly as in a screen take.
public enum CameraRecordingStartDecision: Equatable, Sendable {
    case allowed
    case needsCameraPermission
    /// The camera is fine but the narration is not allowed: record picture only.
    case recordsWithoutMicrophone
}

public enum RecordingPermissionGate {
    public static func cameraRecordingDecision(
        for state: RecordingPermissionState,
        microphoneEnabled: Bool
    ) -> CameraRecordingStartDecision {
        guard state.cameraGranted else {
            return .needsCameraPermission
        }
        if microphoneEnabled && !state.microphoneGranted {
            return .recordsWithoutMicrophone
        }
        return .allowed
    }

    public static func decision(
        for state: RecordingPermissionState,
        cameraEnabled: Bool,
        microphoneEnabled: Bool = true
    ) -> RecordingStartDecision {
        guard state.screenRecordingGranted else {
            return .needsScreenRecordingPermission
        }

        var missing: [String] = []
        if cameraEnabled && !state.cameraGranted {
            missing.append(tr("摄像头", "Camera"))
        }
        if microphoneEnabled && !state.microphoneGranted {
            missing.append(tr("麦克风", "Microphone"))
        }

        if missing.isEmpty {
            return .allowed
        }
        return .missingMediaPermissions(missing)
    }
}

import Foundation
import CoreGraphics
import CoreImage
@preconcurrency import AVFoundation
import QuartzCore
import JianLuCore

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("Check failed: \(message)\n", stderr)
        exit(1)
    }
}

func expectClose(_ lhs: Double, _ rhs: Double, _ message: String) {
    expect(abs(lhs - rhs) < 0.0001, message)
}

@main
struct JianLuCoreChecks {
    static func main() async {
        expect(CoreVersion.name == "JianLuCore", "core module exposes its name")
        runTimelineChecks()
        runTimelineEditHistoryChecks()
        runProjectLibraryChecks()
        runRecordingFileStoreChecks()
        runPermissionGateChecks()
        runCameraModeChecks()
        runVoiceTrackChecks()
        runPreferenceChecks()
        runZoomLensGeometryChecks()
        runCameraFrameProcessorChecks()
        runBeautyPipelineChecks()
        runMattePipelineChecks()
        runRetouchPipelineChecks()
        runAnnotationImageRendererChecks()
        runScreenshotMarkupRendererChecks()
        runScreenshotMarkupEditingChecks()

        do {
            try await runVideoCompositorChecks()
        } catch {
            fputs("Video compositor check failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        do {
            try await runCameraTakeChecks()
        } catch {
            fputs("Camera take check failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        print("JianLuCoreChecks passed")
    }
}

private func runTimelineEditHistoryChecks() {
    let original = EditTimeline.fullLength(duration: 12)
    var split = original
    expect(split.split(at: 4), "prepare a split for undo")
    var trimmed = split
    expect(trimmed.deleteSegment(id: split.segments[0].id), "prepare a deletion for undo")
    var history = TimelineEditHistory()
    history.record(original)
    history.record(split)
    expect(history.undo(current: trimmed) == split, "undo restores the deleted clip and its ID")
    expect(history.undo(current: split) == original, "a second undo rejoins the split")
    expect(!history.canUndo && history.canRedo, "history reaches the initial state")
    expect(history.redo(current: original) == split, "redo restores the split")
    expect(history.redo(current: split) == trimmed, "redo removes the same clip")
    _ = history.undo(current: trimmed)
    history.record(split)
    expect(!history.canRedo, "a new edit discards the abandoned redo branch")
}

private func runTimelineChecks() {
    var timeline = EditTimeline.fullLength(duration: 12)
    let splitResult = timeline.split(at: 5)

    expect(splitResult, "timeline splits at a valid source time")
    expect(timeline.segments.count == 2, "split creates two segments")
    expect(timeline.totalExportDuration == 12, "split preserves export duration")

    let trailingSegmentID = timeline.segments[1].id
    expect(timeline.deleteSegment(id: trailingSegmentID), "deletes an existing segment")
    expect(timeline.totalExportDuration == 5, "deleting trailing segment shortens export")
    expect(timeline.exportTime(forSourceTime: 4) == 4, "maps kept source time into export time")
    expect(timeline.exportTime(forSourceTime: 7) == nil, "deleted source time is not exportable")
    expect(!timeline.canSplit(atExportRatio: 0), "timeline cannot split at the start")
    expect(timeline.canSplit(atExportRatio: 0.5), "timeline can split inside a kept segment")
    expect(!timeline.canSplit(atExportRatio: 1), "timeline cannot split at the end")

    let onlySegmentID = timeline.segments[0].id
    expect(!timeline.deleteSegment(id: onlySegmentID), "timeline refuses to delete the final remaining segment")
    expect(timeline.segments.count == 1, "timeline keeps one segment after refusing final deletion")
    expect(timeline.totalExportDuration == 5, "timeline duration is unchanged after refused final deletion")

    let pauseTrimmedTimeline = EditTimeline.excluding(
        sourceDuration: 12,
        ranges: [
            EditSegment(sourceStart: 2, sourceEnd: 5),
            EditSegment(sourceStart: 8, sourceEnd: 10)
        ]
    )
    expect(
        pauseTrimmedTimeline.segments.map { [$0.sourceStart, $0.sourceEnd] } == [[0, 2], [5, 8], [10, 12]],
        "pause ranges are removed from the source timeline"
    )
    expect(pauseTrimmedTimeline.totalExportDuration == 7, "pause removal shortens export duration")
    expect(!pauseTrimmedTimeline.canSplit(atExportTime: 2), "timeline cannot split at a kept segment boundary")
    expect(pauseTrimmedTimeline.canSplit(atExportTime: 3), "timeline can split inside later kept segments")

    let allPausedTimeline = EditTimeline.excluding(
        sourceDuration: 6,
        ranges: [EditSegment(sourceStart: -1, sourceEnd: 8)]
    )
    expect(allPausedTimeline.segments.isEmpty, "an entirely paused recording has no exportable segments")

    let cameraLayout = CameraLayoutEvent(
        time: 3,
        frame: NormalizedRect(x: 0.72, y: 0.62, width: 0.22, height: 0.22),
        shape: .circle,
        isVisible: true
    )
    let project = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/screen.mov"),
        cameraRecordingURL: URL(fileURLWithPath: "/tmp/camera.mov"),
        microphoneRecordingURL: URL(fileURLWithPath: "/tmp/microphone.caf"),
        cameraRecordingOffset: 0.25,
        microphoneRecordingOffset: 0.4,
        events: [.cameraLayout(cameraLayout)],
        timeline: timeline
    )

    expect(project.duration == 5, "project duration follows edit timeline")
    expect(project.events.count == 1, "project stores camera layout events")
    expect(project.microphoneRecordingURL?.lastPathComponent == "microphone.caf", "project stores independent microphone audio")
    expect(project.cameraRecordingOffset == 0.25, "project stores camera alignment offset")
    expect(project.microphoneRecordingOffset == 0.4, "project stores microphone alignment offset")
    let lateMicrophone = RecordingProject(
        screenRecordingURL: project.screenRecordingURL, cameraRecordingURL: nil,
        microphoneRecordingOffset: -0.12, events: [], timeline: project.timeline
    )
    let lateData = try? JSONEncoder().encode(lateMicrophone)
    let reopened = lateData.flatMap { try? JSONDecoder().decode(RecordingProject.self, from: $0) }
    expect(reopened?.microphoneRecordingOffset == -0.12, "a microphone that starts late keeps its delay after reopen")
    expect(project.needsRenderedPreview, "projects with effects need a rendered preview")

    let rawProject = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/raw.mov"),
        cameraRecordingURL: nil,
        events: [],
        timeline: .fullLength(duration: 3)
    )
    expect(!rawProject.needsRenderedPreview, "plain raw projects can use the original recording preview")

    let hiddenCameraOnlyProject = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/hidden-camera.mov"),
        cameraRecordingURL: nil,
        events: [
            .cameraLayout(
                CameraLayoutEvent(
                    time: 0,
                    frame: .defaultCameraFrame,
                    shape: .circle,
                    isVisible: false
                )
            )
        ],
        timeline: .fullLength(duration: 3)
    )
    expect(!hiddenCameraOnlyProject.needsRenderedPreview, "hidden camera layout alone does not require rendered preview")

    let trimmedTailProject = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/trimmed-tail.mov"),
        cameraRecordingURL: nil,
        sourceDuration: 12,
        events: [],
        timeline: EditTimeline(segments: [EditSegment(sourceStart: 0, sourceEnd: 5)])
    )
    expect(trimmedTailProject.needsRenderedPreview, "single-segment tail trims need a rendered preview")

    let legacyProjectJSON = """
    {
      "id": "00000000-0000-0000-0000-000000000001",
      "createdAt": 0,
      "screenRecordingURL": "file:///tmp/legacy-screen.mov",
      "cameraRecordingURL": null,
      "microphoneRecordingURL": null,
      "preferences": {
        "includeAppInterface": false,
        "microphoneEnabled": true,
        "microphoneNoiseReductionEnabled": false,
        "cameraBackgroundStyle": "original",
        "cameraBackgroundBlur": "light",
        "cameraBeautyLevel": 0.25
      },
      "events": [],
      "timeline": {
        "segments": [
          {
            "id": "00000000-0000-0000-0000-000000000002",
            "sourceStart": 0,
            "sourceEnd": 4
          }
        ]
      }
    }
    """
    let legacyProject = try? JSONDecoder().decode(
        RecordingProject.self,
        from: Data(legacyProjectJSON.utf8)
    )
    expect(legacyProject?.sourceDuration == 4, "legacy projects derive source duration from the timeline")
    expect(legacyProject?.cameraRecordingOffset == 0, "legacy projects default camera offset to zero")
    expect(legacyProject?.microphoneRecordingOffset == 0, "legacy projects default microphone offset to zero")

    let roundTrippedData = try? JSONEncoder().encode(trimmedTailProject)
    let roundTrippedProject = roundTrippedData.flatMap {
        try? JSONDecoder().decode(RecordingProject.self, from: $0)
    }
    expect(roundTrippedProject?.sourceDuration == 12, "project round trip preserves source duration")
    expect(roundTrippedProject?.cameraRecordingOffset == 0, "project round trip preserves default camera offset")
    expect(roundTrippedProject?.microphoneRecordingOffset == 0, "project round trip preserves default microphone offset")
    expect(roundTrippedProject?.needsRenderedPreview == true, "project round trip preserves rendered preview requirements")

    let zoomedProject = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/zoomed.mov"),
        cameraRecordingURL: nil,
        events: [
            .zoom(ZoomEvent(time: 0.5, magnification: 1.8, focus: NormalizedPoint(x: 0.25, y: 0.35))),
            .zoom(ZoomEvent(time: 2, magnification: 1, focus: NormalizedPoint(x: 0.25, y: 0.35))),
            .zoom(ZoomEvent(time: 7, magnification: 2.2, focus: NormalizedPoint(x: 0.75, y: 0.4))),
            .zoom(ZoomEvent(time: 9, magnification: 1, focus: NormalizedPoint(x: 0.75, y: 0.4)))
        ],
        timeline: EditTimeline(
            segments: [
                EditSegment(sourceStart: 0, sourceEnd: 4),
                EditSegment(sourceStart: 6, sourceEnd: 10)
            ]
        )
    )
    let zoomStates = zoomedProject.exportedZoomStates()
    expect(zoomStates.map(\.time) == [0, 0.5, 2, 5, 7], "zoom states are remapped through edited timeline")
    expect(zoomStates[1].magnification == 1.8, "hold zoom records the enlarged state")
    expect(zoomStates[3].focus == NormalizedPoint(x: 0.75, y: 0.4), "zoom focus is preserved after trimming")

    let cameraTimelineProject = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/camera-layout.mov"),
        cameraRecordingURL: URL(fileURLWithPath: "/tmp/camera-layout-camera.mov"),
        events: [
            .cameraLayout(CameraLayoutEvent(time: 0, frame: .defaultCameraFrame, shape: .circle, isVisible: true)),
            .cameraLayout(CameraLayoutEvent(time: 2, frame: NormalizedRect(x: 0.08, y: 0.10, width: 0.20, height: 0.20), shape: .circle, isVisible: true)),
            .cameraLayout(CameraLayoutEvent(time: 5, frame: NormalizedRect(x: 0.08, y: 0.10, width: 0.20, height: 0.20), shape: .circle, isVisible: false)),
            .cameraLayout(CameraLayoutEvent(time: 8, frame: NormalizedRect(x: 0.60, y: 0.55, width: 0.24, height: 0.24), shape: .square, isVisible: true))
        ],
        timeline: EditTimeline(
            segments: [
                EditSegment(sourceStart: 0, sourceEnd: 4),
                EditSegment(sourceStart: 7, sourceEnd: 10)
            ]
        )
    )
    let cameraStates = cameraTimelineProject.exportedCameraLayoutStates()
    expect(cameraStates.map(\.time) == [0, 2, 4, 5], "camera layout states are remapped through edited timeline")
    expect(cameraStates[2].isVisible == false, "camera hidden state in a trimmed gap carries into the next kept segment")
    expect(cameraStates[3].shape == .square, "camera shape changes are preserved for export")
    expect(cameraStates[3].frame == NormalizedRect(x: 0.60, y: 0.55, width: 0.24, height: 0.24), "camera frame changes are preserved for export")

    let annotation = AnnotationEvent(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!,
        time: 1,
        tool: .arrow,
        points: [
            StrokePoint(time: 1, point: NormalizedPoint(x: 0.1, y: 0.1)),
            StrokePoint(time: 1.4, point: NormalizedPoint(x: 0.4, y: 0.4))
        ],
        colorHex: "#FF3B30",
        lineWidth: 5
    )
    let laterAnnotation = AnnotationEvent(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000011")!,
        time: 6,
        tool: .highlight,
        points: [
            StrokePoint(time: 6, point: NormalizedPoint(x: 0.2, y: 0.2)),
            StrokePoint(time: 6.2, point: NormalizedPoint(x: 0.8, y: 0.2))
        ],
        colorHex: "#FFD43B",
        lineWidth: 18
    )
    let removedGapAnnotation = AnnotationEvent(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000012")!,
        time: 3,
        tool: .rectangle,
        points: [
            StrokePoint(time: 3, point: NormalizedPoint(x: 0.12, y: 0.12)),
            StrokePoint(time: 3.2, point: NormalizedPoint(x: 0.48, y: 0.48))
        ],
        colorHex: "#FF3B30",
        lineWidth: 5
    )
    let annotatedProject = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/annotations.mov"),
        cameraRecordingURL: nil,
        events: [
            .annotation(annotation),
            .annotation(removedGapAnnotation),
            .annotation(laterAnnotation),
            .annotationClear(AnnotationClearEvent(time: 8))
        ],
        timeline: EditTimeline(
            segments: [
                EditSegment(sourceStart: 0, sourceEnd: 2),
                EditSegment(sourceStart: 5, sourceEnd: 10)
            ]
        )
    )
    let exportedAnnotationEvents = annotatedProject.exportedAnnotationEvents()
    expect(exportedAnnotationEvents.map(\.time) == [1, 2, 3, 5], "annotation and clear events are remapped through edited timeline")
    expect(!exportedAnnotationEvents.contains { event in
        if case .annotation(let annotation) = event {
            return annotation.id == removedGapAnnotation.id
        }
        return false
    }, "annotations created inside removed ranges do not leak into later kept segments")
    expect(exportedAnnotationEvents[1] == .annotation(AnnotationEvent(
        id: annotation.id,
        time: 2,
        tool: annotation.tool,
        points: [
            StrokePoint(time: 2, point: NormalizedPoint(x: 0.1, y: 0.1)),
            StrokePoint(time: 2, point: NormalizedPoint(x: 0.4, y: 0.4))
        ],
        colorHex: annotation.colorHex,
        lineWidth: annotation.lineWidth
    )), "active annotations carry into later kept segments")
    expect(exportedAnnotationEvents.last == .annotationClear(AnnotationClearEvent(time: 5)), "annotation clear events are remapped for export")

    let gapClearProject = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/gap-clear.mov"),
        cameraRecordingURL: nil,
        events: [
            .annotation(annotation),
            .annotationClear(AnnotationClearEvent(time: 3))
        ],
        timeline: EditTimeline(
            segments: [
                EditSegment(sourceStart: 0, sourceEnd: 2),
                EditSegment(sourceStart: 5, sourceEnd: 7)
            ]
        )
    )
    let gapClearEvents = gapClearProject.exportedAnnotationEvents()
    expect(gapClearEvents.map(\.time) == [1, 2], "clear events in removed ranges are applied at the next kept boundary")
    expect(gapClearEvents.last == .annotationClear(AnnotationClearEvent(time: 2)), "gap clear prevents old annotations from carrying forward")

    let boundaryClearProject = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/boundary-clear.mov"),
        cameraRecordingURL: nil,
        events: [
            .annotation(annotation),
            .annotationClear(AnnotationClearEvent(time: 5))
        ],
        timeline: EditTimeline(
            segments: [
                EditSegment(sourceStart: 0, sourceEnd: 2),
                EditSegment(sourceStart: 5, sourceEnd: 7)
            ]
        )
    )
    let boundaryClearEvents = boundaryClearProject.exportedAnnotationEvents()
    expect(boundaryClearEvents == [
        .annotation(annotation),
        .annotationClear(AnnotationClearEvent(time: 2))
    ], "clear events at a kept segment boundary prevent stale annotations from carrying forward")
}

private func runProjectLibraryChecks() {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("jianlu-project-library-\(UUID().uuidString)", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var projects: [RecordingProject] = []
        for index in 0..<4 {
            let screenURL = directory.appendingPathComponent("screen-\(index).mov")
            FileManager.default.createFile(atPath: screenURL.path, contents: Data("screen-\(index)".utf8))
            projects.append(
                RecordingProject(
                    createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
                    screenRecordingURL: screenURL,
                    cameraRecordingURL: nil,
                    sourceDuration: 10,
                    events: [],
                    timeline: .fullLength(duration: 10)
                )
            )
        }

        let storeURL = directory.appendingPathComponent("projects.json")
        try RecordingProjectLibrary.save(projects, to: storeURL, limit: 3)
        let loadedProjects = try RecordingProjectLibrary.load(from: storeURL, limit: 10)
        expect(loadedProjects.count == 3, "project library saves only the recent project limit")
        expect(loadedProjects.map(\.screenRecordingURL.lastPathComponent) == ["screen-0.mov", "screen-1.mov", "screen-2.mov"], "project library preserves recent ordering")

        try FileManager.default.removeItem(at: projects[1].screenRecordingURL)
        let filteredProjects = try RecordingProjectLibrary.load(from: storeURL, limit: 10)
        expect(filteredProjects.map(\.screenRecordingURL.lastPathComponent) == ["screen-0.mov", "screen-2.mov"], "project library filters missing screen recordings")

        let cameraURL = directory.appendingPathComponent("camera.mov")
        let microphoneURL = directory.appendingPathComponent("microphone.caf")
        FileManager.default.createFile(atPath: cameraURL.path, contents: Data("camera".utf8))
        FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8))
        let screenWithMissingSidecars = directory.appendingPathComponent("screen-sidecars.mov")
        FileManager.default.createFile(atPath: screenWithMissingSidecars.path, contents: Data("screen-sidecars".utf8))
        let sidecarProject = RecordingProject(
            screenRecordingURL: screenWithMissingSidecars,
            cameraRecordingURL: cameraURL,
            microphoneRecordingURL: microphoneURL,
            cameraRecordingOffset: 0.3,
            microphoneRecordingOffset: 0.4,
            sourceDuration: 10,
            events: [
                .cameraLayout(CameraLayoutEvent(time: 0, frame: .defaultCameraFrame, shape: .circle, isVisible: true))
            ],
            timeline: .fullLength(duration: 10)
        )
        let sidecarStoreURL = directory.appendingPathComponent("sidecars.json")
        try RecordingProjectLibrary.save([sidecarProject], to: sidecarStoreURL)
        try FileManager.default.removeItem(at: cameraURL)
        try FileManager.default.removeItem(at: microphoneURL)
        let loadedSidecarProjects = try RecordingProjectLibrary.load(from: sidecarStoreURL)
        expect(loadedSidecarProjects.count == 1, "project library keeps screen recordings when optional sidecars are missing")
        expect(loadedSidecarProjects[0].cameraRecordingURL == nil, "project library clears missing camera sidecars")
        expect(loadedSidecarProjects[0].microphoneRecordingURL == nil, "project library clears missing microphone sidecars")
        expect(loadedSidecarProjects[0].cameraRecordingOffset == 0, "project library clears missing camera offsets")
        expect(loadedSidecarProjects[0].microphoneRecordingOffset == 0, "project library clears missing microphone offsets")
        expect(!loadedSidecarProjects[0].needsRenderedPreview, "missing camera sidecars do not force rendered previews")

        let missingStoreURL = directory.appendingPathComponent("missing.json")
        let missingProjects = try RecordingProjectLibrary.load(from: missingStoreURL, limit: 10)
        expect(missingProjects.isEmpty, "missing project library starts empty")
    } catch {
        fputs("Project library check failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

private func runRecordingFileStoreChecks() {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("jianlu-file-store-\(UUID().uuidString)", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let firstURL = try RecordingFileStore.makeRecordingURL(
            prefix: "export",
            directoryPath: directory.path,
            date: date,
            uniqueID: "abcdef12"
        )
        expect(firstURL.lastPathComponent == "export-20231114-221320-000-abcdef12.mov", "recording file names include timestamp and unique suffix")

        FileManager.default.createFile(atPath: firstURL.path, contents: Data())
        let secondURL = try RecordingFileStore.makeRecordingURL(
            prefix: "export",
            directoryPath: directory.path,
            date: date,
            uniqueID: "abcdef12"
        )
        expect(secondURL.lastPathComponent == "export-20231114-221320-000-abcdef12-2.mov", "recording file names avoid existing collisions")

        let audioURL = try RecordingFileStore.makeRecordingURL(
            prefix: "microphone",
            extension: "caf",
            directoryPath: directory.path,
            date: date,
            uniqueID: "abc-def-345"
        )
        expect(audioURL.pathExtension == "caf", "recording file store preserves requested file extension")
        expect(audioURL.deletingLastPathComponent() == directory, "recording file store honors custom directories")
    } catch {
        fputs("Recording file store check failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

private func runPreferenceChecks() {
    let smallRegion = RecordingRegion(displayID: 1, x: 10, y: 10, width: 40, height: 40)
    expect(!smallRegion.isUsable, "tiny recording regions are rejected")

    let usableRegion = RecordingRegion(displayID: 1, x: 20, y: 30, width: 640, height: 360)
    expect(usableRegion.isUsable, "normal recording regions are usable")
    let screenCaptureSourceRect = usableRegion.screenCaptureSourceRect(
        displayPointWidth: 1440,
        displayPointHeight: 900
    )
    expect(
        screenCaptureSourceRect == CGRect(x: 20, y: 30, width: 640, height: 360),
        "ScreenCaptureKit source rect remains in display points on retina displays"
    )
    let screenCaptureOutputSize = usableRegion.screenCaptureOutputSize(
        displayPixelWidth: 2880,
        displayPixelHeight: 1800,
        displayPointWidth: 1440,
        displayPointHeight: 900
    )
    expect(screenCaptureOutputSize == CGSize(width: 1280, height: 720), "ScreenCaptureKit output size scales region points to pixels")

    let retinaSourceRect = usableRegion.sourceRect(
        displayPixelWidth: 2880,
        displayPixelHeight: 1800,
        displayPointWidth: 1440,
        displayPointHeight: 900
    )
    expect(retinaSourceRect == CGRect(x: 40, y: 60, width: 1280, height: 720), "retina source rect converts points to pixels")

    let overflowingRegion = RecordingRegion(displayID: 1, x: 1400, y: 880, width: 200, height: 200)
    let clampedSourceRect = overflowingRegion.sourceRect(
        displayPixelWidth: 2880,
        displayPixelHeight: 1800,
        displayPointWidth: 1440,
        displayPointHeight: 900
    )
    expect(clampedSourceRect == CGRect(x: 2480, y: 1400, width: 400, height: 400), "source rect clamps after scaling to pixels")

    let savedCameraFrame = NormalizedRect(x: 0.12, y: 0.18, width: 0.28, height: 0.28)
    let preferences = RecordingPreferences(
        includeAppInterface: false,
        cameraEnabled: false,
        microphoneEnabled: false,
        microphoneNoiseReductionEnabled: true,
        cameraBackgroundStyle: .graphite,
        cameraBackgroundBlur: .medium,
        cameraBeauty: CameraBeautySettings(smoothing: 4, whitening: 0.6, faceSlimming: 0.3),
        cameraFrame: savedCameraFrame,
        cameraShape: .square,
        zoomShortcut: .controlOptionSpace,
        zoomMouseButton: .right,
        captureShortcutPreset: .macReplacement,
        screenshotAutoCopyOnFinish: false,
        screenshotFreezesScreen: false,
        recordingDirectoryPath: "/tmp/jianlu-checks",
        lastSelectedRegion: usableRegion
    )
    expect(!preferences.cameraEnabled, "camera preference can be disabled")
    expect(!preferences.microphoneEnabled, "microphone preference can be disabled")
    expect(preferences.microphoneNoiseReductionEnabled, "microphone noise reduction preference can be enabled")
    expect(preferences.cameraBeauty.smoothing == 1, "beauty smoothing is clamped to 1")
    expect(preferences.cameraBeauty.whitening == 0.6, "beauty whitening is stored on its own")
    expect(preferences.cameraBeauty.faceSlimming == 0.3, "face slimming is stored on its own")
    expect(preferences.cameraBeauty.isEnabled, "any non-zero beauty control enables processing")
    expect(preferences.cameraBeauty.needsFaceDetection, "face slimming needs the face detection pass")
    expect(!CameraBeautySettings.off.isEnabled, "all-zero beauty skips processing entirely")
    expect(!CameraBeautySettings.off.needsFaceDetection, "all-zero beauty never pays for face detection")
    // The skin mask is weighted toward the face so walls and wooden shelves that share
    // skin's chroma are left alone — that needs the face box even without slimming.
    expect(
        CameraBeautySettings(smoothing: 0.4, whitening: 0, faceSlimming: 0).needsFaceDetection,
        "smoothing alone uses the face box for its skin prior"
    )
    expect(
        CameraBeautySettings.refined.smoothing > CameraBeautySettings.natural.smoothing
            && CameraBeautySettings.refined.faceSlimming > CameraBeautySettings.natural.faceSlimming,
        "the 精致 preset retouches harder than 自然"
    )
    expect(CameraBeautySettings(legacyLevel: 0.4).smoothing == 0.4, "the old single beauty slider migrates to smoothing")
    expect(CameraBeautySettings(legacyLevel: 0.4).faceSlimming == 0, "migrated settings never switch on face slimming by surprise")
    expect(CameraBackgroundStyle.allCases.contains(.custom), "a custom image background is available")
    expect(CameraBackgroundStyle.custom.usesCustomImage, "the custom style is the one that paints a user image")
    expect(!CameraBackgroundStyle.office.usesCustomImage, "built-in scenes are not custom images")
    expect(preferences.cameraFrame == savedCameraFrame, "camera avatar frame preference is stored")
    expect(preferences.cameraShape == .square, "camera avatar shape preference is stored")
    expect(preferences.zoomShortcut == .controlOptionSpace, "zoom shortcut preference is stored")
    expect(preferences.zoomMouseButton == .right, "zoom mouse button preference is stored")
    expect(RecordingPreferences.defaults.zoomMouseButton == .middle, "clicking the middle mouse button zooms by default")
    expect(ZoomMouseButton.middle.pressedButtonMask == 1 << 2, "middle mouse button maps to the NSEvent middle button bit")
    expect(ZoomMouseButton.left.pressedButtonMask == 1, "left mouse button maps to the NSEvent left button bit")
    expect(ZoomMouseButton.right.pressedButtonMask == 1 << 1, "right mouse button maps to the NSEvent right button bit")
    expect(ZoomMouseButton.off.pressedButtonMask == 0, "mouse zoom can be turned off entirely")
    expect(ZoomMouseButton.allCases.allSatisfy { !$0.displayName.isEmpty }, "every mouse zoom button has a Chinese display name")
    expect(preferences.captureShortcutPreset == .macReplacement, "capture shortcut preset preference is stored")
    expect(!preferences.screenshotAutoCopyOnFinish, "screenshot auto-copy preference can be disabled")
    expect(RecordingPreferences.defaults.screenshotFreezesScreen, "screenshots freeze the screen at the shortcut by default")

    // Cropping the frozen full-display still down to the selection: the still is in
    // pixels, the selection is in display points.
    let frozenCrop = RecordingRegion(displayID: 1, x: 100, y: 50, width: 400, height: 300)
        .sourceRect(
            displayPixelWidth: 2940,
            displayPixelHeight: 1912,
            displayPointWidth: 1470,
            displayPointHeight: 956
        )
    expect(
        frozenCrop == CGRect(x: 200, y: 100, width: 800, height: 600),
        "the frozen screenshot is cropped with the region scaled from points to the still's pixels"
    )
    let frozenFullScreenCrop = RecordingRegion(displayID: 1, x: 0, y: 0, width: 1470, height: 956)
        .sourceRect(
            displayPixelWidth: 2940,
            displayPixelHeight: 1912,
            displayPointWidth: 1470,
            displayPointHeight: 956
        )
    expect(
        frozenFullScreenCrop == CGRect(x: 0, y: 0, width: 2940, height: 1912),
        "a full-screen selection keeps the whole frozen still"
    )
    expect(preferences.captureShortcutPreset.detail.contains("⇧⌘4"), "mac replacement preset names the screenshot shortcut")
    expect(preferences.captureShortcutPreset.detail.contains("阻止 macOS 原生"), "mac replacement preset explains that it suppresses original system shortcuts")
    expect(RecordingPreferences.defaults.captureShortcutPreset.detail.contains("不拦截"), "default capture shortcut preset leaves original macOS shortcuts enabled")
    expect(!preferences.zoomShortcut.displayName.isEmpty, "zoom shortcut has a display name")
    expect(preferences.recordingDirectoryPath == "/tmp/jianlu-checks", "recording directory path is stored")
    expect(preferences.lastSelectedRegion == usableRegion, "last selected region is stored")
    expect(AnnotationTool.rectangle.isShapeTool, "rectangle annotation is a shape tool")
    expect(AnnotationTool.ellipse.isShapeTool, "ellipse annotation is a shape tool")
    expect(CameraBackgroundStyle.allCases.contains(.office), "real office background is available")
    expect(CameraBackgroundBlur.strong.displayName == "重度", "strong background blur uses natural Chinese wording")

    let invalidCameraFramePreferences = RecordingPreferences(
        includeAppInterface: false,
        cameraBackgroundStyle: .original,
        cameraBackgroundBlur: .off,
        cameraBeauty: .natural,
        cameraFrame: NormalizedRect(x: -0.5, y: 1.4, width: 0.02, height: 0.9)
    )
    expect(
        invalidCameraFramePreferences.cameraFrame == NormalizedRect(x: 0, y: 0.55, width: 0.08, height: 0.45),
        "camera avatar frame preference is clamped to a usable visible range"
    )

    expectClose(NormalizedRect.minCameraFrameSize, 0.08, "camera avatar minimum size stays usable")
    expectClose(NormalizedRect.maxCameraFrameSize, 0.45, "camera avatar maximum size avoids covering too much screen")
    let centeredCameraFrame = NormalizedRect(x: 0.70, y: 0.60, width: 0.20, height: 0.20)
        .resizedCameraFrame(size: 0.32)
    expectClose(centeredCameraFrame.width, 0.32, "camera avatar resize applies the requested square size")
    expectClose(centeredCameraFrame.height, 0.32, "camera avatar resize keeps the avatar square")
    expectClose(centeredCameraFrame.x + centeredCameraFrame.width / 2, 0.80, "camera avatar resize preserves center x when possible")
    expectClose(centeredCameraFrame.y + centeredCameraFrame.height / 2, 0.70, "camera avatar resize preserves center y when possible")
    let edgeCameraFrame = NormalizedRect(x: 0.90, y: 0.90, width: 0.20, height: 0.20)
        .resizedCameraFrame(size: 0.32)
    expectClose(edgeCameraFrame.x, 0.68, "camera avatar resize clamps right edge back on screen")
    expectClose(edgeCameraFrame.y, 0.68, "camera avatar resize clamps bottom edge back on screen")

    let legacyPreferencesJSON = """
    {
      "includeAppInterface": true,
      "microphoneEnabled": true,
      "microphoneNoiseReductionEnabled": false,
      "cameraBackgroundStyle": "office",
      "cameraBackgroundBlur": "light",
      "cameraBeautyLevel": 0.3,
      "recordingDirectoryPath": "/tmp/legacy-jianlu"
    }
    """
    let legacyPreferences = try? JSONDecoder().decode(
        RecordingPreferences.self,
        from: Data(legacyPreferencesJSON.utf8)
    )
    expect(legacyPreferences?.zoomShortcut == .controlOptionCommandZ, "legacy preferences get the default zoom shortcut")
    expect(legacyPreferences?.captureShortcutPreset == .jianLuDefault, "legacy preferences get the default capture shortcut preset")
    expect(legacyPreferences?.screenshotAutoCopyOnFinish == true, "legacy preferences auto-copy screenshots by default")
    expect(legacyPreferences?.screenshotFreezesScreen == true, "legacy preferences get the frozen-screen screenshot default")
    expect(!RecordingPreferences.defaults.cameraEnabled, "new screen recordings start without a camera")
    expect(legacyPreferences?.cameraEnabled == false, "missing camera settings leave the camera off")
    let enabledCamera = try? JSONDecoder().decode(RecordingPreferences.self, from: Data(#"{"cameraEnabled":true}"#.utf8))
    expect(enabledCamera?.cameraEnabled == true, "an explicitly enabled camera stays enabled")
    expect(legacyPreferences?.cameraFrame == .defaultCameraFrame, "legacy preferences get the default camera frame")
    expect(legacyPreferences?.cameraShape == .circle, "legacy preferences get the default camera shape")
    expect(legacyPreferences?.cameraBeauty.smoothing == 0.3, "a legacy beauty level becomes the smoothing amount")
    expect(legacyPreferences?.cameraBeauty.faceSlimming == 0, "legacy recordings do not gain face slimming")
    expect(legacyPreferences?.language == .system, "legacy preferences follow the system language")
    expect(legacyPreferences?.zoomMouseButton == .middle, "legacy preferences get the default middle-button mouse zoom")
    expect(legacyPreferences?.recordingDirectoryPath == "/tmp/legacy-jianlu", "legacy preferences keep the recording path")

    let encodedPreferences = try? JSONEncoder().encode(preferences)
    let decodedPreferences = encodedPreferences.flatMap {
        try? JSONDecoder().decode(RecordingPreferences.self, from: $0)
    }
    expect(decodedPreferences?.screenshotAutoCopyOnFinish == false, "screenshot auto-copy preference round-trips when disabled")
    expect(decodedPreferences?.zoomMouseButton == .right, "zoom mouse button preference round-trips")
    expect(decodedPreferences?.screenshotFreezesScreen == false, "screen freeze preference round-trips when disabled")

    runCameraBubbleGeometryChecks()
    runLocalizationChecks()
}

/// The whole UI is bilingual through `tr(zh, en)`, so switching the language has to
/// switch every localized string the model exposes.
private func runLocalizationChecks() {
    let original = L10n.current
    defer { L10n.setLanguage(original) }

    L10n.setLanguage(.chinese)
    expect(L10n.current == .chinese, "the language can be forced to Chinese")
    expect(tr("中文", "English") == "中文", "tr picks the Chinese string")
    expect(CameraFrameShape.ellipse.displayName == "椭圆", "shape names follow the language")
    expect(CameraBackgroundStyle.custom.displayName == "自定义图片", "background names follow the language")
    expect(ZoomMouseButton.middle.displayName == "鼠标中键", "mouse button names follow the language")
    expect(AnnotationTool.arrow.displayName == "箭头", "annotation tool names follow the language")

    L10n.setLanguage(.english)
    expect(tr("中文", "English") == "English", "tr picks the English string")
    expect(CameraFrameShape.ellipse.displayName == "Oval", "shape names switch to English")
    expect(CameraBackgroundStyle.custom.displayName == "Custom Image", "background names switch to English")
    expect(ZoomMouseButton.middle.displayName == "Middle button", "mouse button names switch to English")
    expect(AnnotationTool.arrow.displayName == "Arrow", "annotation tool names switch to English")
    expect(CaptureShortcutPreset.macReplacement.detail.contains("⇧⌘3"), "the English shortcut blurb still names the keys")

    expect(AppLanguage.chinese.resolved == .chinese, "an explicit language resolves to itself")
    expect(AppLanguage.english.resolved == .english, "an explicit language resolves to itself")
    expect(AppLanguage.system.resolved != .system, "the system language always resolves to a concrete language")
    expect(AppLanguage.allCases.count == 3, "language options are system, Chinese and English")
}

/// The camera bubble geometry both the live overlay and the export compositor use.
/// "圆形" must be a real circle on any aspect ratio; "椭圆" is the shape that keeps
/// the frame's own aspect ratio and therefore looks like an oval.
private func runCameraBubbleGeometryChecks() {
    expect(CameraFrameShape.allCases.contains(.ellipse), "an explicit oval camera avatar shape is available")
    expect(CameraFrameShape.ellipse.displayName == "椭圆", "the oval camera avatar shape is named 椭圆")
    expect(CameraFrameShape.circle.usesSquareBubble, "圆形 camera avatar uses a square box so it stays a true circle")
    expect(CameraFrameShape.square.usesSquareBubble, "方形 camera avatar uses a square box")
    expect(CameraFrameShape.roundedSquare.usesSquareBubble, "圆角方形 camera avatar uses a square box")
    expect(!CameraFrameShape.ellipse.usesSquareBubble, "椭圆 camera avatar keeps the frame aspect ratio")

    let wideCanvas = CGSize(width: 1600, height: 900)
    let avatarFrame = NormalizedRect(x: 0.5, y: 0.4, width: 0.22, height: 0.22)

    let circleBubble = avatarFrame.cameraBubbleRect(in: wideCanvas, shape: .circle)
    expectClose(circleBubble.width, 352, "圆形 camera avatar takes its size from the width fraction")
    expectClose(circleBubble.height, 352, "圆形 camera avatar is square on a 16:9 canvas, so it renders as a true circle")

    let ellipseBubble = avatarFrame.cameraBubbleRect(in: wideCanvas, shape: .ellipse)
    expectClose(ellipseBubble.width, 352, "椭圆 camera avatar keeps the width fraction")
    expectClose(ellipseBubble.height, 198, "椭圆 camera avatar follows the canvas aspect ratio")
    expect(ellipseBubble.width > ellipseBubble.height, "椭圆 camera avatar really is an oval, unlike 圆形")

    let offscreenFrame = NormalizedRect(x: 0.95, y: 0.95, width: 0.22, height: 0.22)
    for shape in CameraFrameShape.allCases {
        let bubble = offscreenFrame.cameraBubbleRect(in: wideCanvas, shape: shape)
        expect(bubble.minX >= -0.001 && bubble.minY >= -0.001, "\(shape.displayName) camera avatar stays inside the canvas")
        expect(
            bubble.maxX <= wideCanvas.width + 0.001 && bubble.maxY <= wideCanvas.height + 0.001,
            "\(shape.displayName) camera avatar never hangs off the canvas edge"
        )
    }
}

private func runAnnotationImageRendererChecks() {
    guard let baseImage = makeSolidImage(width: 80, height: 80, color: (r: 255, g: 255, b: 255)) else {
        expect(false, "annotation image renderer test creates a base image")
        return
    }
    let annotation = AnnotationEvent(
        time: 0,
        tool: .pen,
        points: [
            StrokePoint(time: 0, point: NormalizedPoint(x: 0.10, y: 0.50)),
            StrokePoint(time: 0, point: NormalizedPoint(x: 0.90, y: 0.50))
        ],
        colorHex: "#FF3B30",
        lineWidth: 10
    )
    guard let rendered = AnnotationImageRenderer.render(baseImage: baseImage, annotations: [annotation]) else {
        expect(false, "annotation image renderer produces an output image")
        return
    }
    let center = pixelColor(in: rendered, x: 40, y: 40)
    let untouchedCorner = pixelColor(in: rendered, x: 4, y: 4)
    expect(center.r > 180 && center.g < 120 && center.b < 120, "annotation image renderer burns doodles into the screenshot image")
    expect(untouchedCorner.r > 230 && untouchedCorner.g > 230 && untouchedCorner.b > 230, "annotation image renderer leaves untouched pixels intact")

    let topAnnotation = AnnotationEvent(
        time: 0,
        tool: .line,
        points: [
            StrokePoint(time: 0, point: NormalizedPoint(x: 0.10, y: 0.10)),
            StrokePoint(time: 0, point: NormalizedPoint(x: 0.90, y: 0.10))
        ],
        colorHex: "#FF3B30",
        lineWidth: 8
    )
    guard let topRendered = AnnotationImageRenderer.render(baseImage: baseImage, annotations: [topAnnotation]) else {
        expect(false, "annotation image renderer produces a top-line output image")
        return
    }
    let topPixel = pixelColor(in: topRendered, x: 40, y: 8)
    let bottomPixel = pixelColor(in: topRendered, x: 40, y: 72)
    expect(topPixel.r > 180 && topPixel.g < 120 && topPixel.b < 120, "screenshot annotations use top-origin normalized coordinates")
    expect(bottomPixel.r > 230 && bottomPixel.g > 230 && bottomPixel.b > 230, "screenshot annotations are not vertically flipped when saved")
}

private func runScreenshotMarkupEditingChecks() {
    func corners(_ markup: ScreenshotMarkup, _ message: String) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        guard case .stroke(let annotation) = markup,
              let first = annotation.points.first?.point,
              let last = annotation.points.last?.point else {
            expect(false, message)
            return (0, 0, 0, 0)
        }
        return (min(first.x, last.x), min(first.y, last.y), max(first.x, last.x), max(first.y, last.y))
    }

    let rectangle = ScreenshotMarkup.stroke(
        AnnotationEvent(
            time: 0,
            tool: .rectangle,
            points: [
                StrokePoint(time: 0, point: NormalizedPoint(x: 0.1, y: 0.1)),
                StrokePoint(time: 0, point: NormalizedPoint(x: 0.3, y: 0.3))
            ],
            colorHex: AnnotationStyle.penColorHex,
            lineWidth: 5
        )
    )

    let moved = rectangle.moved(by: CGSize(width: 0.5, height: 0.2))
    let movedCorners = corners(moved, "a moved rectangle is still a stroke")
    expectClose(movedCorners.minX, 0.6, "moving a rectangle shifts its left edge")
    expectClose(movedCorners.minY, 0.3, "moving a rectangle shifts its top edge")
    expectClose(movedCorners.maxX, 0.8, "moving a rectangle keeps its width")
    expectClose(movedCorners.maxY, 0.5, "moving a rectangle keeps its height")
    expect(moved.id == rectangle.id, "moved markup keeps its identity so a drag never loses hold of it")

    // Dragged off the edge, the shape slides along it instead of collapsing.
    let pushed = corners(rectangle.moved(by: CGSize(width: 5, height: -5)), "a clamped rectangle is still a stroke")
    expectClose(pushed.minX, 0.8, "a rectangle dragged past the right edge stops there")
    expectClose(pushed.maxX, 1.0, "a rectangle dragged past the right edge keeps its width")
    expectClose(pushed.minY, 0.0, "a rectangle dragged past the top edge stops there")
    expectClose(pushed.maxY, 0.2, "a rectangle dragged past the top edge keeps its height")

    let resized = corners(
        rectangle.resized(handle: .bottomRight, to: NormalizedPoint(x: 0.5, y: 0.62)),
        "a resized rectangle is still a stroke"
    )
    expectClose(resized.minX, 0.1, "the bottom-right grip pins the left edge")
    expectClose(resized.minY, 0.1, "the bottom-right grip pins the top edge")
    expectClose(resized.maxX, 0.5, "the bottom-right grip moves the right edge")
    expectClose(resized.maxY, 0.62, "the bottom-right grip moves the bottom edge")

    let flipped = corners(
        rectangle.resized(handle: .topLeft, to: NormalizedPoint(x: 0.5, y: 0.5)),
        "a flipped rectangle is still a stroke"
    )
    expectClose(flipped.minX, 0.3, "a grip dragged past the far corner flips the box instead of inverting it")
    expectClose(flipped.maxX, 0.5, "a flipped box keeps positive width")

    let arrow = ScreenshotMarkup.stroke(
        AnnotationEvent(
            time: 0,
            tool: .arrow,
            points: [
                StrokePoint(time: 0, point: NormalizedPoint(x: 0.2, y: 0.2)),
                StrokePoint(time: 0, point: NormalizedPoint(x: 0.8, y: 0.8))
            ],
            colorHex: AnnotationStyle.penColorHex,
            lineWidth: 5
        )
    )
    guard case .stroke(let repointed) = arrow.resized(handle: .end, to: NormalizedPoint(x: 0.4, y: 0.9)) else {
        expect(false, "a repointed arrow is still a stroke")
        return
    }
    expectClose(repointed.points[0].point.x, 0.2, "moving an arrow's tip leaves its tail alone")
    expectClose(repointed.points[1].point.x, 0.4, "an arrow's tip follows its grip")
    expectClose(repointed.points[1].point.y, 0.9, "an arrow's tip follows its grip vertically")

    let text = ScreenshotMarkup.text(ScreenshotTextMarkup(text: "Hi", anchor: NormalizedPoint(x: 0.3, y: 0.3)))
    guard case .text(let movedText) = text.moved(by: CGSize(width: 0.1, height: -0.1)) else {
        expect(false, "moved text is still text")
        return
    }
    expectClose(movedText.anchor.x, 0.4, "text follows a drag horizontally")
    expectClose(movedText.anchor.y, 0.2, "text follows a drag vertically")

    let freehand = ScreenshotMarkup.stroke(
        AnnotationEvent(
            time: 0,
            tool: .pen,
            points: (0..<5).map { StrokePoint(time: 0, point: NormalizedPoint(x: 0.1 + Double($0) * 0.05, y: 0.4)) },
            colorHex: AnnotationStyle.penColorHex,
            lineWidth: 5
        )
    )
    expect(
        freehand.resized(handle: .bottomRight, to: NormalizedPoint(x: 0.9, y: 0.9)) == freehand,
        "freehand strokes have no grips and are left alone by a resize"
    )

    // A moved mosaic must actually hide a different part of the picture, not just
    // report new numbers: the editing maths and the renderer have to agree.
    guard let baseImage = makeGradientImage(width: 96, height: 96) else {
        expect(false, "screenshot markup editing test creates a base image")
        return
    }
    let mosaic = ScreenshotMarkup.mosaic(
        ScreenshotMosaicMarkup(rect: NormalizedRect(x: 0, y: 0, width: 0.5, height: 0.5), blockSize: 8)
    )
    guard let rendered = ScreenshotMarkupRenderer.render(
        baseImage: baseImage,
        markups: [mosaic.moved(by: CGSize(width: 0.5, height: 0.5))]
    ) else {
        expect(false, "screenshot markup renderer handles a moved mosaic")
        return
    }
    let vacatedA = pixelColor(in: rendered, x: 2, y: 2)
    let vacatedB = pixelColor(in: rendered, x: 6, y: 6)
    expect(
        vacatedA.r != vacatedB.r || vacatedA.g != vacatedB.g,
        "the area a mosaic was dragged away from is sharp again"
    )
    let coveredA = pixelColor(in: rendered, x: 50, y: 50)
    let coveredB = pixelColor(in: rendered, x: 54, y: 54)
    expect(
        coveredA.r == coveredB.r && coveredA.g == coveredB.g && coveredA.b == coveredB.b,
        "the area a mosaic was dragged onto is pixelated"
    )
}

private func runScreenshotMarkupRendererChecks() {
    guard let baseImage = makeGradientImage(width: 96, height: 96) else {
        expect(false, "screenshot markup renderer test creates a base image")
        return
    }

    let stroke = AnnotationEvent(
        time: 0,
        tool: .line,
        points: [
            StrokePoint(time: 0, point: NormalizedPoint(x: 0.10, y: 0.82)),
            StrokePoint(time: 0, point: NormalizedPoint(x: 0.90, y: 0.82))
        ],
        colorHex: "#FF3B30",
        lineWidth: 8
    )
    let markups: [ScreenshotMarkup] = [
        .mosaic(
            ScreenshotMosaicMarkup(
                rect: NormalizedRect(x: 0, y: 0, width: 0.50, height: 0.50),
                blockSize: 8
            )
        ),
        .stroke(stroke),
        .text(
            ScreenshotTextMarkup(
                text: "Hi",
                anchor: NormalizedPoint(x: 0.58, y: 0.18),
                colorHex: "#FF3B30",
                fontSize: 24
            )
        )
    ]

    guard let rendered = ScreenshotMarkupRenderer.render(baseImage: baseImage, markups: markups) else {
        expect(false, "screenshot markup renderer produces an output image")
        return
    }

    let mosaicA = pixelColor(in: rendered, x: 2, y: 2)
    let mosaicB = pixelColor(in: rendered, x: 6, y: 6)
    expect(
        mosaicA.r == mosaicB.r && mosaicA.g == mosaicB.g && mosaicA.b == mosaicB.b,
        "screenshot markup renderer pixelates pixels inside a mosaic block"
    )

    let linePixel = pixelColor(in: rendered, x: 48, y: 79)
    expect(linePixel.r > 180 && linePixel.g < 120 && linePixel.b < 120, "screenshot markup renderer preserves stroke annotations")

    expect(
        hasRedPixel(in: rendered, xRange: 54..<90, yRange: 8..<42),
        "screenshot markup renderer burns text into the screenshot image"
    )
}

private func runZoomLensGeometryChecks() {
    let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let region = RecordingRegion(displayID: 1, x: 100, y: 120, width: 600, height: 400)
    let focus = ZoomLensGeometry.normalizedFocus(
        mouseLocation: CGPoint(x: 400, y: 580),
        screenFrame: screenFrame,
        recordingRegion: region
    )
    expect(abs(focus.x - 0.5) < 0.001, "zoom focus uses the recording region x coordinate")
    expect(abs(focus.y - 0.5) < 0.001, "zoom focus uses top-origin recording region y coordinate")

    let fullScreenFocus = ZoomLensGeometry.normalizedFocus(
        mouseLocation: CGPoint(x: 720, y: 450),
        screenFrame: screenFrame,
        recordingRegion: nil
    )
    expect(abs(fullScreenFocus.x - 0.5) < 0.001, "full-screen zoom focus maps x into normalized space")
    expect(abs(fullScreenFocus.y - 0.5) < 0.001, "full-screen zoom focus maps y into normalized space")

    // WYSIWYG guard: the region the presenter sees magnified in the live overlay must
    // be the region the exported video magnifies. The live frame is y-down, the export
    // transform is y-up, so the vertical edges are compared after flipping.
    let wysiwygCaptureSize = CGSize(width: 1600, height: 900)
    let wysiwygFocus = NormalizedPoint(x: 0.32, y: 0.71)
    let wysiwygDepth = 2.1
    let liveZoomFrame = ZoomLensGeometry(lensSize: wysiwygCaptureSize).zoomedRegionImageFrame(
        captureSize: wysiwygCaptureSize,
        focus: wysiwygFocus,
        magnification: wysiwygDepth
    )
    let exportRenderRect = CGRect(origin: .zero, size: wysiwygCaptureSize)
    let exportedZoomFrame = exportRenderRect.applying(
        ExportZoomTimeline.transform(
            for: ExportZoomEffect(depth: wysiwygDepth, focusX: wysiwygFocus.x, focusY: wysiwygFocus.y),
            in: exportRenderRect,
            flipsY: true
        )
    )
    expectClose(liveZoomFrame.width, exportedZoomFrame.width, "live zoom magnifies the same width the export does")
    expectClose(liveZoomFrame.height, exportedZoomFrame.height, "live zoom magnifies the same height the export does")
    expectClose(liveZoomFrame.minX, exportedZoomFrame.minX, "live zoom and exported zoom keep the same horizontal region")
    expectClose(
        liveZoomFrame.minY,
        wysiwygCaptureSize.height - exportedZoomFrame.maxY,
        "live zoom and exported zoom keep the same vertical region"
    )

    // The live overlay ramps its magnification on the export's own curve, so it never
    // shows a zoom depth the exported frame at that moment will not have.
    expectClose(ExportZoomTimeline.rampedDepth(target: 2, elapsed: 0), 1, "live zoom opens from 1x like the export")
    expectClose(
        ExportZoomTimeline.rampedDepth(target: 2, elapsed: ExportZoomTimeline.rampInSeconds),
        2,
        "live zoom reaches the target depth when the export ramp completes"
    )
    expectClose(
        ExportZoomTimeline.rampedDepth(target: 2, elapsed: ExportZoomTimeline.rampInSeconds / 2),
        1.5,
        "live zoom follows the export smoothstep ramp"
    )
    let rampStates = [
        ZoomEvent(time: 0, magnification: 2, focus: wysiwygFocus),
        ZoomEvent(time: 5, magnification: 1, focus: wysiwygFocus)
    ]
    let rampingExportEffect = ExportZoomTimeline.activeEffect(states: rampStates, duration: 6, at: 0.2)
    expectClose(
        rampingExportEffect?.depth ?? 0,
        ExportZoomTimeline.rampedDepth(target: 2, elapsed: 0.2),
        "live overlay depth matches the exported frame depth while the zoom ramps in"
    )

    let zoomRegion = ExportZoomTimeline.regions(
        from: [
            ZoomEvent(time: 0.2, magnification: 1.8, focus: NormalizedPoint(x: 0.02, y: 0.98)),
            ZoomEvent(time: 1.4, magnification: 1, focus: NormalizedPoint(x: 0.02, y: 0.98))
        ],
        duration: 2
    )
    expect(zoomRegion == [
        ExportZoomRegion(
            start: 0.2,
            end: 1.4,
            depth: 1.8,
            focus: NormalizedPoint(x: 0.02, y: 0.98)
        )
    ], "export zoom regions preserve the clicked focus even near the edge")
    let edgeFocusEffect = ExportZoomTimeline.activeEffect(
        states: [
            ZoomEvent(time: 0.2, magnification: 1.8, focus: NormalizedPoint(x: 0.02, y: 0.98)),
            ZoomEvent(time: 1.4, magnification: 1, focus: NormalizedPoint(x: 0.02, y: 0.98))
        ],
        duration: 2,
        at: 0.8
    )
    expect(edgeFocusEffect?.focusX == 0.02, "export zoom keeps the clicked x focus near the recording edge")
    expect(edgeFocusEffect?.focusY == 0.98, "export zoom keeps the clicked y focus near the recording edge")
    let edgeAnchor = CGPoint(x: 20, y: 10)
    let anchoredTransform = ExportZoomTimeline.transform(
        for: ExportZoomEffect(depth: 1.8, focusX: 0.02, focusY: 0.98),
        in: CGRect(x: 0, y: 0, width: 1000, height: 500),
        flipsY: true
    )
    let transformedAnchor = edgeAnchor.applying(anchoredTransform)
    expect(abs(transformedAnchor.x - edgeAnchor.x) < 0.001, "export zoom transform anchors the clicked x point")
    expect(abs(transformedAnchor.y - edgeAnchor.y) < 0.001, "export zoom transform anchors the clicked y point")
    let smallMoveFocusEffect = ExportZoomTimeline.activeEffect(
        states: [
            ZoomEvent(time: 0.2, magnification: 1.8, focus: NormalizedPoint(x: 0.20, y: 0.20)),
            ZoomEvent(time: 0.25, magnification: 1.8, focus: NormalizedPoint(x: 0.26, y: 0.26)),
            ZoomEvent(time: 1.4, magnification: 1, focus: NormalizedPoint(x: 0.26, y: 0.26))
        ],
        duration: 2,
        at: 0.3
    )
    expect(smallMoveFocusEffect?.focusX == 0.26, "export zoom follows small mouse movements exactly")
    expect(smallMoveFocusEffect?.focusY == 0.26, "export zoom follows small vertical mouse movements exactly")
    let earlyProgress = ExportZoomTimeline.animationProgress(for: zoomRegion[0], at: 0.3)
    let holdProgress = ExportZoomTimeline.animationProgress(for: zoomRegion[0], at: 0.8)
    let lateProgress = ExportZoomTimeline.animationProgress(for: zoomRegion[0], at: 1.35)
    expect(earlyProgress > 0 && earlyProgress < 1, "export zoom ramps in instead of snapping")
    expect(holdProgress == 1, "export zoom holds at full depth between ramps")
    expect(lateProgress > 0 && lateProgress < 1, "export zoom ramps out smoothly")
    let guidedFocusEffect = ExportZoomTimeline.activeEffect(
        states: [
            ZoomEvent(time: 0.2, magnification: 1.8, focus: NormalizedPoint(x: 0.20, y: 0.20)),
            ZoomEvent(time: 0.8, magnification: 1.8, focus: NormalizedPoint(x: 0.88, y: 0.86)),
            ZoomEvent(time: 1.4, magnification: 1, focus: NormalizedPoint(x: 0.88, y: 0.86))
        ],
        duration: 2,
        at: 0.9
    )
    expect(guidedFocusEffect?.focusX == 0.88, "export zoom follows cursor focus exactly")
    expect(guidedFocusEffect?.focusY == 0.86, "export zoom follows cursor focus vertically exactly")
}

private func runCameraFrameProcessorChecks() {
    let width = 64
    let height = 64
    var pixelBuffer: CVPixelBuffer?
    let attributes: [String: Any] = [
        kCVPixelBufferCGImageCompatibilityKey as String: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:]
    ]
    let result = CVPixelBufferCreate(
        nil,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attributes as CFDictionary,
        &pixelBuffer
    )
    expect(result == kCVReturnSuccess, "camera frame processor test creates a pixel buffer")
    guard let pixelBuffer else {
        expect(false, "camera frame processor test has a pixel buffer")
        return
    }
    fill(pixelBuffer, width: width, height: height, color: (r: 0, g: 0, b: 0))

    let processor = CameraFrameProcessor()
    let originalPreferences = RecordingPreferences(
        includeAppInterface: false,
        cameraBackgroundStyle: .original,
        cameraBackgroundBlur: .off,
        cameraBeauty: .off
    )
    guard let originalImage = processor.makePreviewImage(from: pixelBuffer, preferences: originalPreferences) else {
        expect(false, "camera frame processor renders original preview image")
        return
    }
    let originalPixel = pixelColor(in: originalImage, x: width / 2, y: height / 2)
    expect(originalPixel.r < 5 && originalPixel.g < 5 && originalPixel.b < 5, "original camera processing keeps unchanged pixels")

    let virtualBackgroundPreferences = RecordingPreferences(
        includeAppInterface: false,
        cameraBackgroundStyle: .studioBlue,
        cameraBackgroundBlur: .off,
        cameraBeauty: .off
    )
    guard let processedImage = processor.makePreviewImage(from: pixelBuffer, preferences: virtualBackgroundPreferences) else {
        expect(false, "camera frame processor renders virtual background preview image")
        return
    }
    let processedPixel = pixelColor(in: processedImage, x: width / 2, y: height / 2)
    expect(
        processedPixel.b > processedPixel.r + 10 && processedPixel.b > 15,
        "virtual camera background visibly changes pixels even when segmentation has no mask"
    )

    let realisticBackgroundPreferences = RecordingPreferences(
        includeAppInterface: false,
        cameraBackgroundStyle: .office,
        cameraBackgroundBlur: .off,
        cameraBeauty: .off
    )
    guard let realisticImage = processor.makePreviewImage(from: pixelBuffer, preferences: realisticBackgroundPreferences) else {
        expect(false, "camera frame processor renders real photo background preview image")
        return
    }
    let realisticCenter = pixelColor(in: realisticImage, x: width / 2, y: height / 2)
    let realisticCorner = pixelColor(in: realisticImage, x: width / 5, y: height / 5)
    let maximumPhotoChannel = max(
        realisticCenter.r,
        realisticCenter.g,
        realisticCenter.b,
        realisticCorner.r,
        realisticCorner.g,
        realisticCorner.b
    )
    let photoVariation = abs(Int(realisticCenter.r) - Int(realisticCorner.r))
        + abs(Int(realisticCenter.g) - Int(realisticCorner.g))
        + abs(Int(realisticCenter.b) - Int(realisticCorner.b))
    expect(maximumPhotoChannel > 15, "real photo camera backgrounds are loaded from resources")
    expect(photoVariation > 4, "real photo camera backgrounds keep visible spatial detail")

    // The blurred room used to fade to black along the frame border: the blur pulled
    // transparent pixels in from outside the frame.
    fill(pixelBuffer, width: width, height: height, color: (r: 128, g: 128, b: 128))
    let strongBlurPreferences = RecordingPreferences(
        includeAppInterface: false,
        cameraBackgroundStyle: .original,
        cameraBackgroundBlur: .strong,
        cameraBeauty: .off
    )
    guard let blurredRoom = processor.makePreviewImage(from: pixelBuffer, preferences: strongBlurPreferences) else {
        expect(false, "camera frame processor renders the blurred room")
        return
    }
    let blurredCorner = pixelColor(in: blurredRoom, x: 0, y: 0)
    let blurredMiddle = pixelColor(in: blurredRoom, x: width / 2, y: height / 2)
    expect(
        abs(Int(blurredCorner.g) - Int(blurredMiddle.g)) <= 3,
        "background blur keeps the frame corners as bright as the middle (corner \(blurredCorner.g), middle \(blurredMiddle.g))"
    )
}

private func runVideoCompositorChecks() async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("jianlu-core-checks-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let screenURL = directory.appendingPathComponent("screen.mov")
    let cameraURL = directory.appendingPathComponent("camera.mov")
    let outputURL = directory.appendingPathComponent("composited.mov")
    let annotatedOutputURL = directory.appendingPathComponent("composited-annotated.mov")
    let projectExportOutputURL = directory.appendingPathComponent("project-export.mov")
    try makeSolidColorMovie(url: screenURL, size: CGSize(width: 200, height: 200), color: (r: 20, g: 70, b: 220))
    try makeSolidColorMovie(url: cameraURL, size: CGSize(width: 120, height: 120), color: (r: 230, g: 40, b: 30))
    do {
        try await exportSyntheticCompositorMovie(screenURL: screenURL, cameraURL: cameraURL, outputURL: outputURL, overlaysAnnotation: false)
    } catch {
        throw CheckError("camera compositor export failed: \(error.localizedDescription)")
    }

    let frame: CGImage
    do {
        frame = try await firstFrameImage(from: outputURL)
    } catch {
        throw CheckError("camera compositor frame read failed: \(error.localizedDescription)")
    }
    let center = pixelColor(in: frame, x: 100, y: 100)
    let maskedCorner = pixelColor(in: frame, x: 52, y: 52)
    expect(center.r > 170 && center.g < 90 && center.b < 90, "circle camera compositor keeps camera visible at the center")
    expect(maskedCorner.b > 150 && maskedCorner.r < 100, "circle camera compositor masks the camera corners")

    // 椭圆: a 140×50 bubble centered in the 200×200 frame. Sampling proves the export
    // really draws a wide oval instead of falling back to the square bubble the other
    // shapes use (a square bubble would cover x=100,y=130 as well).
    let ellipseOutputURL = directory.appendingPathComponent("composited-ellipse.mov")
    do {
        try await exportSyntheticCompositorMovie(
            screenURL: screenURL,
            cameraURL: cameraURL,
            outputURL: ellipseOutputURL,
            overlaysAnnotation: false,
            cameraState: CameraLayoutEvent(
                time: 0,
                frame: NormalizedRect(x: 0.15, y: 0.375, width: 0.7, height: 0.25),
                shape: .ellipse,
                isVisible: true
            )
        )
    } catch {
        throw CheckError("ellipse camera compositor export failed: \(error.localizedDescription)")
    }
    let ellipseFrame: CGImage
    do {
        ellipseFrame = try await firstFrameImage(from: ellipseOutputURL)
    } catch {
        throw CheckError("ellipse camera compositor frame read failed: \(error.localizedDescription)")
    }
    let ellipseCenter = pixelColor(in: ellipseFrame, x: 100, y: 100)
    let ellipseWideEdge = pixelColor(in: ellipseFrame, x: 35, y: 100)
    let ellipseBelowBubble = pixelColor(in: ellipseFrame, x: 100, y: 130)
    expect(ellipseCenter.r > 170 && ellipseCenter.b < 90, "ellipse camera compositor keeps camera visible at the center")
    expect(ellipseWideEdge.r > 150 && ellipseWideEdge.b < 110, "ellipse camera bubble spans the full frame width")
    expect(ellipseBelowBubble.b > 150 && ellipseBelowBubble.r < 100, "ellipse camera bubble stays short instead of falling back to a square box")

    do {
        try await exportSyntheticCompositorMovie(screenURL: screenURL, cameraURL: cameraURL, outputURL: annotatedOutputURL, overlaysAnnotation: true)
    } catch {
        throw CheckError("annotated compositor export failed: \(error.localizedDescription)")
    }
    let annotatedFrame: CGImage
    do {
        annotatedFrame = try await firstFrameImage(from: annotatedOutputURL)
    } catch {
        throw CheckError("annotated compositor frame read failed: \(error.localizedDescription)")
    }
    // The annotation runs along the bottom; sample it where the camera bubble does
    // not cover it. The center stays red because the camera correctly composites on
    // top of annotations, mirroring the live overlay z-order.
    let annotatedStripe = pixelColor(in: annotatedFrame, x: 100, y: 170)
    let annotatedCenter = pixelColor(in: annotatedFrame, x: 100, y: 100)
    expect(annotatedStripe.g > 150 && annotatedStripe.r < 120, "camera compositor still renders annotation overlays")
    expect(annotatedCenter.r > 150 && annotatedCenter.g < 110, "camera bubble composites on top of annotations (matches live z-order)")

    let projectExport = RecordingProject(
        screenRecordingURL: screenURL,
        cameraRecordingURL: cameraURL,
        sourceDuration: 0.5,
        events: [
            .cameraLayout(
                CameraLayoutEvent(
                    time: 0,
                    frame: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                    shape: .circle,
                    isVisible: true
                )
            ),
            .annotation(
                AnnotationEvent(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000021")!,
                    time: 0,
                    tool: .line,
                    points: [
                        StrokePoint(time: 0, point: NormalizedPoint(x: 0.10, y: 0.85)),
                        StrokePoint(time: 0, point: NormalizedPoint(x: 0.90, y: 0.85))
                    ],
                    colorHex: "#14E62E",
                    lineWidth: 18
                )
            )
        ],
        timeline: .fullLength(duration: 0.5)
    )
    do {
        try await exportProjectMovie(projectExport, outputURL: projectExportOutputURL)
    } catch {
        throw CheckError("project export failed: \(error.localizedDescription)")
    }
    let projectFrame: CGImage
    do {
        projectFrame = try await firstFrameImage(from: projectExportOutputURL)
    } catch {
        throw CheckError("project export frame read failed: \(error.localizedDescription)")
    }
    let projectCameraCenter = pixelColor(in: projectFrame, x: 100, y: 100)
    let projectAnnotationPixel = pixelColor(in: projectFrame, x: 100, y: 170)
    expect(projectCameraCenter.r > 170 && projectCameraCenter.g < 90, "project export keeps picture-in-picture visible in the final movie")
    expect(projectAnnotationPixel.g > 140 && projectAnnotationPixel.r < 140, "project export renders annotations in the final movie")

    let zoomSourceURL = directory.appendingPathComponent("zoom-source.mov")
    let zoomOutputURL = directory.appendingPathComponent("zoomed.mov")
    do {
        try makeQuadrantMovie(url: zoomSourceURL, size: CGSize(width: 200, height: 200))
        try await exportSyntheticCompositorMovie(
            screenURL: zoomSourceURL,
            cameraURL: nil,
            outputURL: zoomOutputURL,
            zoomStates: [
                ZoomEvent(time: 0, magnification: 2, focus: NormalizedPoint(x: 0.25, y: 0.25))
            ],
            overlaysAnnotation: false
        )
    } catch {
        throw CheckError("custom compositor zoom-only export failed: \(error.localizedDescription)")
    }
    let zoomedFrame: CGImage
    do {
        zoomedFrame = try await firstFrameImage(from: zoomOutputURL)
    } catch {
        throw CheckError("custom compositor zoom-only frame read failed: \(error.localizedDescription)")
    }
    let anchoredZoomFocus = pixelColor(in: zoomedFrame, x: 50, y: 50)
    expect(
        anchoredZoomFocus.g > 170 && anchoredZoomFocus.r < 90 && anchoredZoomFocus.b < 90,
        "custom compositor keeps the zoom focus pinned under the original cursor point"
    )
}

/// Camera-only takes need the camera, not Screen Recording; projects remember they were
/// camera takes; and a take with its sound inside the movie plays straight from the
/// file, while one with a separate voice track gets a rendered preview that carries it.
private func runCameraModeChecks() {
    let cameraOnly = RecordingPermissionState(screenRecordingGranted: false, cameraGranted: true, microphoneGranted: true)
    expect(
        RecordingPermissionGate.cameraRecordingDecision(for: cameraOnly, microphoneEnabled: true) == .allowed,
        "a camera take does not need Screen Recording"
    )
    let noCamera = RecordingPermissionState(screenRecordingGranted: true, cameraGranted: false, microphoneGranted: true)
    expect(
        RecordingPermissionGate.cameraRecordingDecision(for: noCamera, microphoneEnabled: true) == .needsCameraPermission,
        "a camera take cannot start without the camera"
    )
    let noMicrophone = RecordingPermissionState(screenRecordingGranted: false, cameraGranted: true, microphoneGranted: false)
    expect(
        RecordingPermissionGate.cameraRecordingDecision(for: noMicrophone, microphoneEnabled: true) == .recordsWithoutMicrophone,
        "a denied microphone turns a camera take into picture only instead of blocking it"
    )
    expect(
        RecordingPermissionGate.cameraRecordingDecision(for: noMicrophone, microphoneEnabled: false) == .allowed,
        "a switched-off microphone needs no permission"
    )

    // The background is one 关闭 / 虚化 / 替换 decision, stored through style + blur.
    var background = RecordingPreferences.defaults
    expect(background.cameraBackgroundMode == .blur, "the default light blur reads as 虚化, not as off")
    background.setCameraBackgroundMode(.off)
    expect(
        background.cameraBackgroundStyle == .original && background.cameraBackgroundBlur == .off,
        "background off is the real background with no blur at all"
    )
    expect(background.cameraBackgroundMode == .off, "background off reads back as off")
    background.setCameraBackgroundMode(.blur)
    expect(
        background.cameraBackgroundStyle == .original && background.cameraBackgroundBlur == .medium,
        "turning blur on from off starts at a visible amount"
    )
    background.setCameraBackgroundMode(.replace, replacement: .bookshelf)
    expect(
        background.cameraBackgroundStyle == .bookshelf && background.cameraBackgroundMode == .replace,
        "replace returns to the scene picked last time"
    )
    background.setCameraBackgroundMode(.replace, replacement: .original)
    expect(background.cameraBackgroundStyle == .office, "replace never stores the original as its replacement")
    background.setCameraBackgroundMode(.off)
    expect(background.cameraBackgroundMode == .off, "a replaced background can be switched off in one step")
    expect(!CameraBackgroundStyle.replacements.contains(.original), "the replace menu does not offer the original background")

    let take = RecordingProject(
        screenRecordingURL: URL(fileURLWithPath: "/tmp/camera-take.mov"),
        cameraRecordingURL: nil,
        events: [],
        timeline: .fullLength(duration: 4),
        captureMode: .camera
    )
    expect(!take.needsRenderedPreview, "a camera take with its sound inside the movie plays straight from the file")
    var takeWithVoiceTrack = take
    takeWithVoiceTrack.microphoneRecordingURL = URL(fileURLWithPath: "/tmp/voice.caf")
    expect(takeWithVoiceTrack.needsRenderedPreview, "a camera take with a separate noise-reduced voice track renders a preview that carries the sound")

    do {
        let encoded = try JSONEncoder().encode(take)
        let decoded = try JSONDecoder().decode(RecordingProject.self, from: encoded)
        expect(decoded.captureMode == .camera, "camera projects remember they were camera takes")
        guard var fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            expect(false, "a camera project encodes to a JSON object")
            return
        }
        fields.removeValue(forKey: "captureMode")
        let legacy = try JSONDecoder().decode(RecordingProject.self, from: JSONSerialization.data(withJSONObject: fields))
        expect(legacy.captureMode == .screen, "projects saved before camera mode existed open as screen recordings")
    } catch {
        expect(false, "camera projects round-trip through the saved library: \(error)")
    }
}

/// The camera take writer and export: sound from the camera session lands in the camera
/// movie in step with the picture, the first frame's capture time is reported for lining
/// up a separate voice track, and exporting a camera take keeps the camera's own frame.
private func runCameraTakeChecks() async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("jianlu-camera-take-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let takeURL = directory.appendingPathComponent("camera-take.mov")
    let preferences = RecordingPreferences(
        includeAppInterface: false,
        cameraBackgroundStyle: .original,
        cameraBackgroundBlur: .off,
        cameraBeauty: .off
    )
    let writer = try CameraMovieWriter(outputURL: takeURL, preferences: preferences, recordsAudio: true)
    let firstFrameTime = 100.0
    // A capture session interleaves frames and sound by timestamp. The microphone starts
    // 0.1 s before the first frame, as it does when the studio was already listening.
    var feed: [(time: Double, isFrame: Bool)] = (0..<12).map { (firstFrameTime + Double($0) / 30, true) }
    var soundTime = firstFrameTime - 0.1
    while soundTime < firstFrameTime + 0.4 {
        feed.append((soundTime, false))
        soundTime += 1024.0 / 48_000
    }
    feed.sort { $0.time < $1.time }
    for item in feed {
        if item.isFrame {
            writer.append(try makeCameraFrameSampleBuffer(width: 64, height: 48, time: item.time))
        } else {
            writer.appendAudio(try makeToneSampleBuffer(frameCount: 1024, time: item.time))
        }
        // The writer is set up for real time; pace the feed instead of flooding it.
        try await Task.sleep(nanoseconds: 3_000_000)
    }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        writer.finish { continuation.resume(with: $0) }
    }

    expectClose(writer.firstFrameHostTime ?? 0, firstFrameTime, "the writer reports when its first frame was captured")
    let statistics = writer.statistics
    print("camera take writer: \(statistics.framesWritten) of \(statistics.framesOffered) frames written, \(String(format: "%.1f", statistics.averageProcessingMilliseconds)) ms each")
    expect(
        statistics.framesOffered == 12 && statistics.framesWritten >= 10,
        "the writer accounts for every frame it was handed (\(statistics.framesWritten) of \(statistics.framesOffered) written)"
    )
    let takeAsset = AVURLAsset(url: takeURL)
    let frameTracks = try await takeAsset.loadTracks(withMediaType: .video)
    let soundTracks = try await takeAsset.loadTracks(withMediaType: .audio)
    expect(frameTracks.count == 1, "the camera take has one picture track")
    expect(soundTracks.count == 1, "the camera take's sound is written into the camera movie itself")
    if let frames = frameTracks.first, let sound = soundTracks.first {
        let frameRange = try await frames.load(.timeRange)
        let soundRange = try await sound.load(.timeRange)
        let startGap = abs(CMTimeGetSeconds(soundRange.start) - CMTimeGetSeconds(frameRange.start))
        let soundDuration = CMTimeGetSeconds(soundRange.duration)
        print("camera take: sound starts \(Int((startGap * 1000).rounded())) ms from the first frame, \(String(format: "%.2f", soundDuration)) s of sound")
        expect(startGap < 0.03, "sound captured before the first frame is dropped, so sound and picture start together (gap \(startGap) s)")
        expect(soundDuration > 0.3, "the take keeps the sound recorded alongside its frames (\(soundDuration) s)")
    }

    // Exporting a camera take: the camera movie is the whole picture, at its own size.
    let cameraURL = directory.appendingPathComponent("camera-only.mov")
    try makeSolidColorMovie(url: cameraURL, size: CGSize(width: 160, height: 90), color: (r: 210, g: 60, b: 40))
    let project = RecordingProject(
        screenRecordingURL: cameraURL,
        cameraRecordingURL: nil,
        sourceDuration: 0.2,
        events: [],
        timeline: .fullLength(duration: 0.2),
        captureMode: .camera
    )
    let exportURL = directory.appendingPathComponent("camera-only-export.mov")
    try await exportProjectMovie(project, outputURL: exportURL)
    guard let exportedTrack = try await AVURLAsset(url: exportURL).loadTracks(withMediaType: .video).first else {
        throw CheckError("camera take export has no picture")
    }
    let exportedSize = try await exportedTrack.load(.naturalSize)
    expect(
        Int(exportedSize.width) == 160 && Int(exportedSize.height) == 90,
        "a camera take exports at the camera's own frame size (got \(exportedSize))"
    )
    let exportedFrame = try await firstFrameImage(from: exportURL)
    let center = pixelColor(in: exportedFrame, x: 80, y: 45)
    expect(
        center.r > 170 && center.g < 100 && center.b < 100,
        "a camera take exports the camera picture itself, with nothing composited around it"
    )
}

/// The voice-processing microphone copies its one processed voice into every hardware
/// channel (7 on a MacBook Air); written as-is that became a 6.1-channel AAC track in
/// exports. The voice track is written mono instead, sample for sample.
private func runVoiceTrackChecks() {
    let frameCount: AVAudioFrameCount = 480
    // Above two channels AVAudioFormat needs an explicit layout, exactly as the
    // voice-processing input node reports one.
    guard let sevenChannelLayout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 7) else {
        expect(false, "the voice track check builds a seven-channel layout")
        return
    }
    let sevenChannels = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: sevenChannelLayout)
    guard let source = AVAudioPCMBuffer(pcmFormat: sevenChannels, frameCapacity: frameCount),
          let sourceChannels = source.floatChannelData,
          let mono = VoiceTrackFormat.monoFormat(for: sevenChannels) else {
        expect(false, "the voice track check builds a seven-channel buffer")
        return
    }
    source.frameLength = frameCount
    for frame in 0..<Int(frameCount) {
        let sample = Float(sin(2 * Double.pi * 440 * Double(frame) / 48_000)) * 0.5
        for channel in 0..<7 {
            sourceChannels[channel][frame] = sample
        }
    }
    guard let converted = VoiceTrackFormat.monoBuffer(from: source, format: mono),
          let convertedChannels = converted.floatChannelData else {
        expect(false, "a seven-channel voice buffer converts to mono")
        return
    }
    expect(mono.channelCount == 1 && mono.sampleRate == 48_000, "the voice track is mono at the microphone's own rate")
    expect(converted.frameLength == frameCount, "mono conversion keeps every frame")
    expect(
        (0..<Int(frameCount)).allSatisfy { convertedChannels[0][$0] == sourceChannels[0][$0] },
        "mono conversion keeps the processed voice sample for sample"
    )

    // Interleaved input keeps the first channel of every frame.
    guard let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: true),
          let interleaved = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 4),
          let interleavedData = interleaved.floatChannelData,
          let stereoMono = VoiceTrackFormat.monoFormat(for: stereo) else {
        expect(false, "the voice track check builds an interleaved buffer")
        return
    }
    interleaved.frameLength = 4
    for frame in 0..<4 {
        interleavedData[0][frame * 2] = Float(frame)
        interleavedData[0][frame * 2 + 1] = -1
    }
    guard let fromInterleaved = VoiceTrackFormat.monoBuffer(from: interleaved, format: stereoMono),
          let fromInterleavedData = fromInterleaved.floatChannelData else {
        expect(false, "an interleaved voice buffer converts to mono")
        return
    }
    expect(
        (0..<4).allSatisfy { fromInterleavedData[0][$0] == Float($0) },
        "interleaved input keeps the first channel of every frame"
    )
}

private func makeCameraFrameSampleBuffer(width: Int, height: Int, time: Double) throws -> CMSampleBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
          let pixelBuffer else {
        throw CheckError("cannot create a camera frame")
    }
    fill(pixelBuffer, width: width, height: height, color: (r: 190, g: 140, b: 120))

    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
    guard let format else {
        throw CheckError("cannot describe a camera frame")
    }
    var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 30),
        presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 48_000),
        decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(
        allocator: nil,
        imageBuffer: pixelBuffer,
        formatDescription: format,
        sampleTiming: &timing,
        sampleBufferOut: &sampleBuffer
    )
    guard let sampleBuffer else {
        throw CheckError("cannot wrap a camera frame")
    }
    return sampleBuffer
}

/// A 440 Hz tone in the exact format `CameraMovieWriter.microphoneSampleSettings` asks
/// the capture session for.
private func makeToneSampleBuffer(frameCount: Int, time: Double) throws -> CMSampleBuffer {
    var description = AudioStreamBasicDescription(
        mSampleRate: 48_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        mBytesPerPacket: 2,
        mFramesPerPacket: 1,
        mBytesPerFrame: 2,
        mChannelsPerFrame: 1,
        mBitsPerChannel: 16,
        mReserved: 0
    )
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(
        allocator: nil,
        asbd: &description,
        layoutSize: 0,
        layout: nil,
        magicCookieSize: 0,
        magicCookie: nil,
        extensions: nil,
        formatDescriptionOut: &format
    )
    guard let format else {
        throw CheckError("cannot describe microphone sound")
    }

    let samples: [Int16] = (0..<frameCount).map { index in
        Int16(8_000 * sin(2 * Double.pi * 440 * (time + Double(index) / 48_000)))
    }
    let byteCount = frameCount * MemoryLayout<Int16>.size
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(
        allocator: nil,
        memoryBlock: nil,
        blockLength: byteCount,
        blockAllocator: nil,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: byteCount,
        flags: kCMBlockBufferAssureMemoryNowFlag,
        blockBufferOut: &block
    )
    guard let block else {
        throw CheckError("cannot allocate microphone sound")
    }
    let copyStatus = samples.withUnsafeBytes { bytes in
        CMBlockBufferReplaceDataBytes(
            with: bytes.baseAddress!,
            blockBuffer: block,
            offsetIntoDestination: 0,
            dataLength: byteCount
        )
    }
    guard copyStatus == kCMBlockBufferNoErr else {
        throw CheckError("cannot fill microphone sound")
    }

    var sampleBuffer: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: nil,
        dataBuffer: block,
        formatDescription: format,
        sampleCount: frameCount,
        presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 48_000),
        packetDescriptions: nil,
        sampleBufferOut: &sampleBuffer
    )
    guard let sampleBuffer else {
        throw CheckError("cannot wrap microphone sound")
    }
    return sampleBuffer
}

private func exportProjectMovie(_ project: RecordingProject, outputURL: URL) async throws {
    let build = try await ProjectVideoCompositionBuilder.build(project: project)
    guard let export = AVAssetExportSession(asset: build.composition, presetName: AVAssetExportPresetHighestQuality) else {
        throw CheckError("cannot create project export session")
    }
    export.videoComposition = build.videoComposition
    try await export.export(to: outputURL, as: AVFileType.mov)
}

private func makeSolidColorMovie(
    url: URL,
    size: CGSize,
    color: (r: UInt8, g: UInt8, b: UInt8),
    frameCount: Int = 6
) throws {
    try makeSyntheticMovie(url: url, size: size, frameCount: frameCount) { pixelBuffer, width, height in
        fill(pixelBuffer, width: width, height: height, color: color)
    }
}

private func makeQuadrantMovie(url: URL, size: CGSize, frameCount: Int = 6) throws {
    try makeSyntheticMovie(url: url, size: size, frameCount: frameCount) { pixelBuffer, width, height in
        fillQuadrants(pixelBuffer, width: width, height: height)
    }
}

private func makeSyntheticMovie(
    url: URL,
    size: CGSize,
    frameCount: Int,
    fillFrame: (CVPixelBuffer, Int, Int) -> Void
) throws {
    if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
    }

    let width = Int(size.width)
    let height = Int(size.height)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
    )
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
    )

    guard writer.canAdd(input) else {
        throw CheckError("cannot add synthetic video input")
    }
    writer.add(input)
    guard writer.startWriting() else {
        throw writer.error ?? CheckError("cannot start synthetic writer")
    }
    writer.startSession(atSourceTime: .zero)

    guard let pool = adaptor.pixelBufferPool else {
        throw CheckError("cannot create synthetic pixel buffer pool")
    }
    for frameIndex in 0..<frameCount {
        while !input.isReadyForMoreMediaData {
            Thread.sleep(forTimeInterval: 0.01)
        }
        var pixelBuffer: CVPixelBuffer?
        let result = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        guard result == kCVReturnSuccess, let pixelBuffer else {
            throw CheckError("cannot create synthetic pixel buffer")
        }
        fillFrame(pixelBuffer, width, height)
        let time = CMTime(value: CMTimeValue(frameIndex), timescale: 30)
        guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
            throw writer.error ?? CheckError("cannot append synthetic frame")
        }
    }

    input.markAsFinished()
    let semaphore = DispatchSemaphore(value: 0)
    writer.finishWriting {
        semaphore.signal()
    }
    semaphore.wait()
    guard writer.status == .completed else {
        throw writer.error ?? CheckError("synthetic writer did not complete")
    }
}

private func fill(
    _ pixelBuffer: CVPixelBuffer,
    width: Int,
    height: Int,
    color: (r: UInt8, g: UInt8, b: UInt8)
) {
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    for y in 0..<height {
        let row = baseAddress.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        for x in 0..<width {
            let offset = x * 4
            row[offset] = color.b
            row[offset + 1] = color.g
            row[offset + 2] = color.r
            row[offset + 3] = 255
        }
    }
}

private func fillQuadrants(
    _ pixelBuffer: CVPixelBuffer,
    width: Int,
    height: Int
) {
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    for y in 0..<height {
        let row = baseAddress.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        for x in 0..<width {
            let color: (r: UInt8, g: UInt8, b: UInt8)
            if y < height / 2, x < width / 2 {
                color = (r: 30, g: 220, b: 50)
            } else if y < height / 2 {
                color = (r: 30, g: 70, b: 220)
            } else if x < width / 2 {
                color = (r: 230, g: 40, b: 30)
            } else {
                color = (r: 230, g: 220, b: 30)
            }

            let offset = x * 4
            row[offset] = color.b
            row[offset + 1] = color.g
            row[offset + 2] = color.r
            row[offset + 3] = 255
        }
    }
}

private func exportSyntheticCompositorMovie(
    screenURL: URL,
    cameraURL: URL?,
    outputURL: URL,
    zoomStates: [ZoomEvent] = [],
    overlaysAnnotation: Bool,
    cameraState: CameraLayoutEvent = CameraLayoutEvent(
        time: 0,
        frame: NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
        shape: .circle,
        isVisible: true
    )
) async throws {
    let screenAsset = AVURLAsset(url: screenURL)
    guard let screenTrack = try await screenAsset.loadTracks(withMediaType: .video).first else {
        throw CheckError("synthetic screen asset is missing a video track")
    }

    let cameraAsset = cameraURL.map { AVURLAsset(url: $0) }
    let cameraTrack: AVAssetTrack?
    if let cameraAsset {
        cameraTrack = try await cameraAsset.loadTracks(withMediaType: .video).first
        guard cameraTrack != nil else {
            throw CheckError("synthetic camera asset is missing a video track")
        }
    } else {
        cameraTrack = nil
    }

    let composition = AVMutableComposition()
    guard let compositionScreen = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
        throw CheckError("cannot create synthetic screen composition track")
    }

    let duration = CMTime(value: 6, timescale: 30)
    let range = CMTimeRange(start: .zero, duration: duration)
    try compositionScreen.insertTimeRange(range, of: screenTrack, at: .zero)
    var compositionCameraTrackID: CMPersistentTrackID?
    if let cameraTrack {
        guard let compositionCamera = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw CheckError("cannot create synthetic camera composition track")
        }
        try compositionCamera.insertTimeRange(range, of: cameraTrack, at: .zero)
        compositionCameraTrackID = compositionCamera.trackID
    }

    let videoComposition = AVMutableVideoComposition()
    videoComposition.customVideoCompositorClass = CameraShapeVideoCompositor.self
    videoComposition.renderSize = CGSize(width: 200, height: 200)
    videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
    videoComposition.instructions = [
        CameraShapeVideoCompositionInstruction(
            timeRange: range,
            screenTrackID: compositionScreen.trackID,
            cameraTrackID: compositionCameraTrackID,
            renderSize: CGSize(width: 200, height: 200),
            zoomStates: zoomStates,
            annotationEvents: overlaysAnnotation ? [
                .annotation(
                    AnnotationEvent(
                        id: UUID(uuidString: "00000000-0000-0000-0000-000000000020")!,
                        time: 0,
                        tool: .line,
                        // Runs along the bottom (below the centered camera bubble) so
                        // the overlay is visible where it is not covered, while the
                        // camera correctly sits on top at the center — matching the
                        // live overlay z-order (screen < annotations < camera).
                        points: [
                            StrokePoint(time: 0, point: NormalizedPoint(x: 0.10, y: 0.85)),
                            StrokePoint(time: 0, point: NormalizedPoint(x: 0.90, y: 0.85))
                        ],
                        colorHex: "#14E62E",
                        lineWidth: 24
                    )
                )
            ] : [],
            cameraStates: [cameraState]
        )
    ]

    guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
        throw CheckError("cannot create synthetic export session")
    }
    export.videoComposition = videoComposition

    do {
        try await export.export(to: outputURL, as: .mov)
    } catch {
        throw CheckError("synthetic export failed: \(error.localizedDescription)")
    }
}

private func annotationAnimationTool(renderSize: CGSize) -> AVVideoCompositionCoreAnimationTool {
    let parentLayer = CALayer()
    parentLayer.frame = CGRect(origin: .zero, size: renderSize)
    parentLayer.isGeometryFlipped = true

    let videoLayer = CALayer()
    videoLayer.frame = parentLayer.bounds
    parentLayer.addSublayer(videoLayer)

    let marker = CALayer()
    marker.frame = CGRect(x: 88, y: 88, width: 24, height: 24)
    marker.backgroundColor = CGColor(red: 0.08, green: 0.90, blue: 0.18, alpha: 1)
    parentLayer.addSublayer(marker)

    return AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: videoLayer, in: parentLayer)
}

private func firstFrameImage(from url: URL) async throws -> CGImage {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    return try await generator.image(at: CMTime(value: 1, timescale: 30)).image
}

private func makeSolidImage(width: Int, height: Int, color: (r: UInt8, g: UInt8, b: UInt8)) -> CGImage? {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let offset = (y * width + x) * 4
            bytes[offset] = color.r
            bytes[offset + 1] = color.g
            bytes[offset + 2] = color.b
            bytes[offset + 3] = 255
        }
    }

    let context = CGContext(
        data: &bytes,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    return context?.makeImage()
}

private func makeGradientImage(width: Int, height: Int) -> CGImage? {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let offset = (y * width + x) * 4
            bytes[offset] = UInt8(min(255, x * 255 / max(1, width - 1)))
            bytes[offset + 1] = UInt8(min(255, y * 255 / max(1, height - 1)))
            bytes[offset + 2] = 80
            bytes[offset + 3] = 255
        }
    }

    let context = CGContext(
        data: &bytes,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    return context?.makeImage()
}

private func pixelColor(in image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    let width = image.width
    let height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: &bytes,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let clampedX = min(max(0, x), width - 1)
    let clampedY = min(max(0, y), height - 1)
    let offset = (clampedY * width + clampedX) * 4
    return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
}

private func hasRedPixel(in image: CGImage, xRange: Range<Int>, yRange: Range<Int>) -> Bool {
    for y in yRange {
        for x in xRange {
            let pixel = pixelColor(in: image, x: x, y: y)
            if pixel.r > 160 && pixel.g < 140 && pixel.b < 140 {
                return true
            }
        }
    }
    return false
}

private struct CheckError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}

private func runPermissionGateChecks() {
    let noScreen = RecordingPermissionState(
        screenRecordingGranted: false,
        cameraGranted: true,
        microphoneGranted: true
    )
    expect(
        RecordingPermissionGate.decision(for: noScreen, cameraEnabled: true) == .needsScreenRecordingPermission,
        "screen recording permission blocks recording startup"
    )

    let noCamera = RecordingPermissionState(
        screenRecordingGranted: true,
        cameraGranted: false,
        microphoneGranted: true
    )
    expect(
        RecordingPermissionGate.decision(for: noCamera, cameraEnabled: true) == .missingMediaPermissions(["摄像头"]),
        "enabled camera requires camera permission"
    )
    expect(
        RecordingPermissionGate.decision(for: noCamera, cameraEnabled: false) == .allowed,
        "disabled camera does not block recording"
    )

    let noMicrophone = RecordingPermissionState(
        screenRecordingGranted: true,
        cameraGranted: true,
        microphoneGranted: false
    )
    expect(
        RecordingPermissionGate.decision(for: noMicrophone, cameraEnabled: true, microphoneEnabled: false) == .allowed,
        "disabled microphone does not block recording"
    )
}


/// Each retouch control has to actually change the picture on its own, and doing
/// nothing has to stay a true no-op (so "all off" really is the cheap path).
private func runBeautyPipelineChecks() {
    let width = 640
    let height = 360
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
    guard let pixelBuffer = buffer else {
        expect(false, "beauty check allocates a pixel buffer")
        return
    }
    // Mid grey with a patch of textured skin. This used to be a bright block, sampled
    // on its edge on the premise that smoothing *has* to change a hard edge — true of
    // the old whole-frame blur, and exactly what edge-preserving skin smoothing must
    // not do. The measurable promise now is: skin texture flattens (and edges stay put,
    // which `runRetouchPipelineChecks` measures).
    fill(pixelBuffer, width: width, height: height, color: (r: 120, g: 110, b: 105))
    fillChecker(pixelBuffer, x: 80, y: 60, width: 320, height: 240, base: (r: 215, g: 170, b: 145), amplitude: 14)

    let processor = CameraFrameProcessor()
    func preferences(_ beauty: CameraBeautySettings) -> RecordingPreferences {
        RecordingPreferences(
            includeAppInterface: false,
            cameraBackgroundStyle: .original,
            cameraBackgroundBlur: .off,
            cameraBeauty: beauty
        )
    }
    func frame(_ beauty: CameraBeautySettings) -> Bitmap? {
        processor.makePreviewImage(from: pixelBuffer, preferences: preferences(beauty)).flatMap(bitmap(of:))
    }

    guard let untouched = frame(.off),
          let smoothed = frame(CameraBeautySettings(smoothing: 1, whitening: 0, faceSlimming: 0)),
          let whitened = frame(CameraBeautySettings(smoothing: 0, whitening: 1, faceSlimming: 0)) else {
        expect(false, "beauty check renders preview frames")
        return
    }

    // A block of the patch's interior, in Core Image coordinates (y up).
    let patchX = 140..<340
    let patchY = 120..<240
    let untouchedRMS = lumaDeviation(untouched, x: patchX, y: patchY)
    let smoothedRMS = lumaDeviation(smoothed, x: patchX, y: patchY)
    print("  processor 磨皮 at full strength: skin texture RMS \(formatted(untouchedRMS)) → \(formatted(smoothedRMS)) levels")
    expect(smoothedRMS < untouchedRMS * 0.6, "smoothing flattens skin texture through the processor (\(formatted(untouchedRMS)) → \(formatted(smoothedRMS)))")

    // The flat grey surround sits outside the skin band, so only the global share of
    // whitening reaches it — it still has to brighten.
    let flatBefore = untouched.pixel(40, 40)
    let flatAfter = whitened.pixel(40, 40)
    expect(flatAfter.r > flatBefore.r + 5, "whitening brightens the frame")
    expect(flatAfter.g > flatBefore.g + 5, "whitening brightens every channel")

    // Face slimming runs its own detection + warp path; exercise it repeatedly so the
    // detection throttle is executed too, not just the first frame.
    let slimming = CameraBeautySettings(smoothing: 0, whitening: 0, faceSlimming: 1)
    for _ in 0..<12 {
        guard frame(slimming) != nil else {
            expect(false, "face slimming renders a frame even when no face is detected")
            return
        }
    }

    guard let noBeauty = frame(.off) else {
        expect(false, "beauty check renders the untouched frame")
        return
    }
    let noBeautyPixel = noBeauty.pixel(40, 40)
    expect(
        abs(noBeautyPixel.r - 120) <= 2 && abs(noBeautyPixel.g - 110) <= 2,
        "with every control at zero the frame comes through untouched"
    )
}

// MARK: - Measured matte and retouch quality

/// The matte, measured against the approach it replaced on synthetic frames with known
/// geometry (Vision will not find a person in a test pattern, so the masks are drawn).
/// Each number is printed, so a regression shows up as a number, not an adjective.
private func runMattePipelineChecks() {
    let context = CIContext(options: [.cacheIntermediates: false])

    // A presenter on the left meeting the room on the right along a sharp vertical
    // edge that does not sit on the coarse mask's grid.
    let width = 640
    let height = 360
    let trueEdge = 333.3
    let presenter = (r: 200.0, g: 160.0, b: 140.0)
    let room = (r: 70.0, g: 90.0, b: 110.0)
    let guide = syntheticImage(width: width, height: height) { x, _ in
        mixed(presenter, room, coverage: min(max(trueEdge - Double(x), 0), 1))
    }
    // Vision's mask: an eighth of the resolution, a soft 1.5-mask-pixel ramp.
    func coarseMask(edge: Double) -> CIImage {
        syntheticMask(width: width / 8, height: height / 8) { x, _ in
            min(max((edge / 8 - (Double(x) + 0.5)) / 1.5 + 0.5, 0), 1)
        }
    }
    let row = height / 2
    // Only the neighbourhood of the edge: the stretched mask also fades along the frame
    // border, which would otherwise register as a second "edge".
    let window = (Int(trueEdge) - 60)..<(Int(trueEdge) + 60)
    let edgeInWindow = trueEdge - Double(window.lowerBound)
    func profile(_ mask: CIImage) -> [Double]? {
        guard let bitmap = snapshot(mask, context: context, linear: true) else { return nil }
        return window.map { bitmap.value($0, row) }
    }

    let lowRes = coarseMask(edge: trueEdge)
    let legacy = legacyUpsampledMask(lowRes, extent: guide.extent)
    let refined = CameraMatte.refinedMask(lowRes, guide: guide)
    guard let legacyProfile = profile(legacy),
          let refinedProfile = profile(refined),
          let legacyEdge = edgeTransition(legacyProfile, trueEdge: edgeInWindow),
          let refinedEdge = edgeTransition(refinedProfile, trueEdge: edgeInWindow) else {
        expect(false, "matte check measures both edges")
        return
    }
    print("  matte edge 10–90% width: legacy \(formatted(legacyEdge.width)) px → refined \(formatted(refinedEdge.width)) px (refined centre \(formatted(refinedEdge.offset)) px from the true edge)")
    expect(refinedEdge.width <= 3.5, "the refined matte edge is at most 3.5px wide (\(formatted(refinedEdge.width)))")
    expect(refinedEdge.width < legacyEdge.width / 2.5, "the refined matte edge is far tighter than the stretched mask")
    expect(abs(refinedEdge.offset) <= 2, "the refined matte edge lands on the frame's real edge (\(formatted(refinedEdge.offset)) px off)")

    // Shoulders touching the bottom of the frame: the stretched mask faded out there.
    guard let legacyBitmap = snapshot(legacy, context: context, linear: true),
          let refinedBitmap = snapshot(refined, context: context, linear: true) else {
        expect(false, "matte check snapshots the masks")
        return
    }
    let legacyBorder = legacyBitmap.value(100, 0)
    let refinedBorder = refinedBitmap.value(100, 0)
    print("  matte coverage on the frame's bottom row inside the person: legacy \(formatted(legacyBorder)) → refined \(formatted(refinedBorder))")
    expect(refinedBorder > 0.97, "the matte stays opaque where the person meets the frame border (\(formatted(refinedBorder)))")

    // Flicker: Vision's edge jumps by ±0.6 mask pixels frame to frame. Track how far
    // the matte's 50% point moves.
    var legacyPositions: [Double] = []
    var refinedPositions: [Double] = []
    var history: CIImage?
    for frame in 0..<16 {
        let jitter = (frame % 2 == 0 ? 1.0 : -1.0) * 4.8
        let noisy = coarseMask(edge: trueEdge + jitter)
        let smoothed = CameraMatte.temporallySmoothed(noisy, previous: history, previousWeight: 0.3)
        history = smoothed
        guard let legacyFrame = profile(legacyUpsampledMask(noisy, extent: guide.extent)).flatMap({ crossing(0.5, in: $0) }),
              let refinedFrame = profile(CameraMatte.refinedMask(smoothed, guide: guide)).flatMap({ crossing(0.5, in: $0) }) else {
            expect(false, "matte flicker check finds the edge in every frame")
            return
        }
        if frame >= 4 {
            legacyPositions.append(legacyFrame)
            refinedPositions.append(refinedFrame)
        }
    }
    let legacyJitter = standardDeviation(legacyPositions)
    let refinedJitter = standardDeviation(refinedPositions)
    print("  matte edge jitter under ±4.8px mask noise (std of the 50% point): legacy \(formatted(legacyJitter)) px → refined \(formatted(refinedJitter)) px")
    expect(refinedJitter < legacyJitter * 0.35, "the refined matte edge holds still while Vision's mask jitters")

    // Blur mode: a bright face in a darker room.
    let haloWidth = 480
    let haloHeight = 270
    let faceCenter = (x: 240.0, y: 135.0)
    let faceRadius = 80.0
    let bright = (r: 240.0, g: 230.0, b: 220.0)
    let darkRoom = (r: 90.0, g: 95.0, b: 100.0)
    func discCoverage(_ x: Int, _ y: Int) -> Double {
        let distance = hypot(Double(x) + 0.5 - faceCenter.x, Double(y) + 0.5 - faceCenter.y)
        return min(max(faceRadius - distance + 0.5, 0), 1)
    }
    let portrait = syntheticImage(width: haloWidth, height: haloHeight) { x, y in
        mixed(bright, darkRoom, coverage: discCoverage(x, y))
    }
    let portraitMask = syntheticMask(width: haloWidth, height: haloHeight) { x, y in discCoverage(x, y) }
    let blurRadius = 12.0
    let legacyRoom = portrait.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius]).cropped(to: portrait.extent)
    let legacyBlurred = portrait.applyingFilter(
        "CIBlendWithMask",
        parameters: [kCIInputBackgroundImageKey: legacyRoom, kCIInputMaskImageKey: portraitMask]
    )
    let haloFree = CameraMatte.composite(
        person: portrait,
        background: CameraMatte.haloFreeBlur(portrait, personMask: portraitMask, radius: blurRadius),
        mask: portraitMask
    )
    guard let legacyHaloBitmap = snapshot(legacyBlurred, context: context),
          let haloFreeBitmap = snapshot(haloFree, context: context) else {
        expect(false, "blur check renders both versions")
        return
    }
    let nearX = Int(faceCenter.x + faceRadius + 8)
    let farX = 420
    let midY = Int(faceCenter.y)
    let legacyHalo = legacyHaloBitmap.luma(nearX, midY) - legacyHaloBitmap.luma(farX, midY)
    let newHalo = haloFreeBitmap.luma(nearX, midY) - haloFreeBitmap.luma(farX, midY)
    print("  blur-mode halo 8px outside a bright face: legacy +\(formatted(legacyHalo)) levels → \(formatted(newHalo)) levels")
    expect(legacyHalo > 8, "sanity: the old whole-frame blur really smeared the face into the room")
    expect(abs(newHalo) <= 3, "the blurred room carries no halo of the presenter (\(formatted(newHalo)) levels)")

    let legacyCorner = legacyHaloBitmap.luma(1, 1) - legacyHaloBitmap.luma(farX, midY)
    let newCorner = haloFreeBitmap.luma(1, 1) - haloFreeBitmap.luma(farX, midY)
    print("  blurred room at the frame corner vs mid-frame: legacy \(formatted(legacyCorner)) levels → \(formatted(newCorner)) levels")
    expect(abs(newCorner) <= 3, "the blurred room does not darken toward the frame corners (\(formatted(newCorner)) levels)")

    // Backlight fringe: the presenter's outer 2px carry the old window's glow, inside
    // an exact matte (at this 270p size, roughly the 8px glow a 1080p webcam shows
    // against a bright window). Put them in front of a dark new background.
    let skinTone = (r: 200.0, g: 160.0, b: 140.0)
    let glare = (r: 255.0, g: 255.0, b: 250.0)
    let backlit = syntheticImage(width: haloWidth, height: haloHeight) { x, y in
        let depth = faceRadius - hypot(Double(x) + 0.5 - faceCenter.x, Double(y) + 0.5 - faceCenter.y)
        let glow = depth >= 0 && depth < 2 ? 0.7 : 0
        let edgeColour = (
            r: glare.r * glow + skinTone.r * (1 - glow),
            g: glare.g * glow + skinTone.g * (1 - glow),
            b: glare.b * glow + skinTone.b * (1 - glow)
        )
        return mixed(edgeColour, (r: 250, g: 250, b: 245), coverage: min(max(depth + 0.5, 0), 1))
    }
    let newRoom = syntheticImage(width: haloWidth, height: haloHeight) { _, _ in (30, 35, 40) }
    guard let fringeKept = snapshot(CameraMatte.composite(person: backlit, background: newRoom, mask: portraitMask), context: context),
          let fringeCleaned = snapshot(
              CameraMatte.composite(person: backlit, background: newRoom, mask: portraitMask, defringe: true),
              context: context
          ) else {
        expect(false, "fringe check renders both versions")
        return
    }
    let rimX = Int(faceCenter.x + faceRadius - 2)
    let insideX = Int(faceCenter.x + faceRadius - 24)
    let keptExcess = fringeKept.luma(rimX, midY) - fringeKept.luma(insideX, midY)
    let cleanedExcess = fringeCleaned.luma(rimX, midY) - fringeCleaned.luma(insideX, midY)
    print("  backlight glow on the presenter's rim over a new background: kept +\(formatted(keptExcess)) levels → decontaminated +\(formatted(cleanedExcess)) levels")
    expect(keptExcess > 25, "sanity: the synthetic rim really carries the old window's glow")
    expect(cleanedExcess < keptExcess * 0.35, "decontamination takes the old room's glow off the presenter's rim (+\(formatted(cleanedExcess)))")
}

/// 美颜, measured on synthetic frames with a known face box, against the old code.
private func runRetouchPipelineChecks() {
    let context = CIContext(options: [.cacheIntermediates: false])

    // 磨皮: textured skin (±14 levels in 2px cells) meeting dark hair at a hard edge.
    let width = 480
    let height = 270
    let hairEdge = 300
    let skinBase = (r: 215.0, g: 170.0, b: 145.0)
    let hair = (r: 35.0, g: 30.0, b: 28.0)
    let textured = syntheticImage(width: width, height: height) { x, y in
        guard x < hairEdge else { return byteTriple(hair) }
        let bump = (x / 2 + y / 2) % 2 == 0 ? 14.0 : -14.0
        return byteTriple((skinBase.r + bump, skinBase.g + bump, skinBase.b + bump))
    }
    let face = CGRect(x: 40, y: 40, width: 240, height: 190)
    let skin = CameraRetouch.skinMask(for: textured, faces: [face])
    let smoothedFull = CameraRetouch.smoothedSkin(textured, amount: 1, skinMask: skin, faces: [face])
    let smoothedHalf = CameraRetouch.smoothedSkin(textured, amount: 0.5, skinMask: skin, faces: [face])
    let legacySmoothed = legacySmoothedSkin(textured, amount: 1)
    guard let before = snapshot(textured, context: context),
          let full = snapshot(smoothedFull, context: context),
          let half = snapshot(smoothedHalf, context: context),
          let legacyFull = snapshot(legacySmoothed, context: context) else {
        expect(false, "smoothing check renders every version")
        return
    }
    let interiorX = 100..<220
    let interiorY = 90..<180
    let textureBefore = lumaDeviation(before, x: interiorX, y: interiorY)
    let textureFull = lumaDeviation(full, x: interiorX, y: interiorY)
    let textureHalf = lumaDeviation(half, x: interiorX, y: interiorY)
    let textureLegacy = lumaDeviation(legacyFull, x: interiorX, y: interiorY)

    let skinLuma = 0.299 * skinBase.r + 0.587 * skinBase.g + 0.114 * skinBase.b
    let hairLuma = 0.299 * hair.r + 0.587 * hair.g + 0.114 * hair.b
    func hardEdgeWidth(_ bitmap: Bitmap) -> Double? {
        // Averaged over 32 rows, which cancels the 2px checker exactly.
        let columns = (hairEdge - 30)..<(hairEdge + 30)
        let values = columns.map { x -> Double in
            let mean = (120..<152).map { bitmap.luma(x, $0) }.reduce(0, +) / 32
            return (mean - hairLuma) / (skinLuma - hairLuma)
        }
        guard let high = crossing(0.9, in: values), let low = crossing(0.1, in: values) else { return nil }
        return low - high
    }
    guard let edgeBefore = hardEdgeWidth(before),
          let edgeFull = hardEdgeWidth(full),
          let edgeLegacy = hardEdgeWidth(legacyFull) else {
        expect(false, "smoothing check finds the hair edge")
        return
    }
    print("  磨皮 skin texture RMS \(formatted(textureBefore)) levels → 0.5: \(formatted(textureHalf)), 1.0: \(formatted(textureFull)) (legacy 1.0: \(formatted(textureLegacy)))")
    print("  磨皮 hair edge 10–90% width \(formatted(edgeBefore)) px → 1.0: \(formatted(edgeFull)) px (legacy 1.0: \(formatted(edgeLegacy)) px)")
    expect(textureFull < textureBefore * 0.35, "full smoothing removes most skin texture (\(formatted(textureBefore)) → \(formatted(textureFull)))")
    expect(textureHalf < textureBefore * 0.7, "half smoothing visibly evens skin (\(formatted(textureHalf)))")
    expect(edgeFull <= edgeBefore + 2, "smoothing keeps a hard edge within 2px of its original width (\(formatted(edgeFull)) px)")

    // 美白: a skin patch next to a blue shirt, no face box.
    let skinPatch = (r: 200.0, g: 150.0, b: 120.0)
    let bluePatch = (r: 60.0, g: 90.0, b: 180.0)
    let twoPatches = syntheticImage(width: 320, height: 180) { x, _ in byteTriple(x < 160 ? skinPatch : bluePatch) }
    let whiteningMask = CameraRetouch.skinMask(for: twoPatches, faces: [])
    guard let patchesBefore = snapshot(twoPatches, context: context),
          let patchesWhitened = snapshot(CameraRetouch.whitened(twoPatches, amount: 1, skinMask: whiteningMask), context: context),
          let patchesLegacy = snapshot(legacyWhitened(twoPatches, amount: 1), context: context) else {
        expect(false, "whitening check renders every version")
        return
    }
    let skinLift = patchesWhitened.luma(60, 90) - patchesBefore.luma(60, 90)
    let blueLift = patchesWhitened.luma(260, 90) - patchesBefore.luma(260, 90)
    let legacySkinLift = patchesLegacy.luma(60, 90) - patchesBefore.luma(60, 90)
    let legacyBlueLift = patchesLegacy.luma(260, 90) - patchesBefore.luma(260, 90)
    print("  美白 lift at 1.0: skin +\(formatted(skinLift)), blue shirt +\(formatted(blueLift)) levels (legacy: skin +\(formatted(legacySkinLift)), blue +\(formatted(legacyBlueLift)))")
    expect(skinLift >= 18, "whitening clearly brightens skin (+\(formatted(skinLift)))")
    expect(skinLift > blueLift * 2.5, "whitening lands on skin, not on everything (\(formatted(skinLift)) vs \(formatted(blueLift)))")

    // 瘦脸: a face-shaped ellipse inscribed in its box, with dark marks where the mouth
    // corners sit so the check can see whether slimming drags them around.
    let slimWidth = 480
    let slimHeight = 360
    let faceBox = CGRect(x: 170, y: 80, width: 140, height: 180)
    let backdrop = (r: 40.0, g: 45.0, b: 50.0)
    let mouthMark = (r: 120.0, g: 60.0, b: 60.0)
    let mouthY = faceBox.minY + faceBox.height * 0.24
    let mouthCorners = [faceBox.minX + faceBox.width * 0.32, faceBox.maxX - faceBox.width * 0.32]
    let faceFrame = syntheticImage(width: slimWidth, height: slimHeight) { x, y in
        let nx = (Double(x) + 0.5 - faceBox.midX) / (faceBox.width / 2)
        let ny = (Double(y) + 0.5 - faceBox.midY) / (faceBox.height / 2)
        guard nx * nx + ny * ny <= 1 else { return byteTriple(backdrop) }
        let onMouthRow = abs(Double(y) + 0.5 - mouthY) <= 8
        let onCorner = mouthCorners.contains { abs(Double(x) + 0.5 - $0) <= 2 }
        return byteTriple(onMouthRow && onCorner ? mouthMark : skinBase)
    }
    /// Distance between the two mouth-corner marks, from the centroid of dark-ish pixels
    /// near each mark on the mouth row. The windows stay well inside the face, so a jaw
    /// outline moving in cannot drag backdrop pixels into the measurement.
    func mouthWidth(_ image: CIImage) -> Double? {
        guard let bitmap = snapshot(image, context: context) else { return nil }
        let row = Int(mouthY)
        let threshold = (skinLuma + 0.299 * mouthMark.r + 0.587 * mouthMark.g + 0.114 * mouthMark.b) / 2
        func centroid(_ columns: Range<Int>) -> Double? {
            var weight = 0.0
            var sum = 0.0
            for x in columns {
                let depth = max(0, threshold - bitmap.luma(x, row))
                weight += depth
                sum += depth * Double(x)
            }
            return weight > 0 ? sum / weight : nil
        }
        guard let left = centroid(Int(mouthCorners[0] - 10)..<Int(mouthCorners[0] + 10)),
              let right = centroid(Int(mouthCorners[1] - 10)..<Int(mouthCorners[1] + 10)) else { return nil }
        return right - left
    }
    let faceLuma = skinLuma
    let backdropLuma = 0.299 * backdrop.r + 0.587 * backdrop.g + 0.114 * backdrop.b
    func faceWidth(_ image: CIImage, atHeightFraction fraction: Double) -> Double? {
        guard let bitmap = snapshot(image, context: context) else { return nil }
        let y = Int(faceBox.minY + faceBox.height * fraction)
        let values = (0..<slimWidth).map { (bitmap.luma($0, y) - backdropLuma) / (faceLuma - backdropLuma) }
        guard let left = crossing(0.5, in: values), let right = crossing(0.5, in: values, fromEnd: true) else { return nil }
        return right - left
    }
    let jawFraction = 0.28
    let eyeFraction = 0.65
    guard let jawBefore = faceWidth(faceFrame, atHeightFraction: jawFraction),
          let eyesBefore = faceWidth(faceFrame, atHeightFraction: eyeFraction) else {
        expect(false, "slimming check measures the face")
        return
    }
    func reduction(_ image: CIImage, _ fraction: Double, _ baseline: Double) -> Double {
        guard let measured = faceWidth(image, atHeightFraction: fraction) else { return 0 }
        return (baseline - measured) / baseline * 100
    }
    let newHalf = reduction(CameraRetouch.slimmedFace(faceFrame, amount: 0.5, faces: [faceBox]), jawFraction, jawBefore)
    let newFull = reduction(CameraRetouch.slimmedFace(faceFrame, amount: 1, faces: [faceBox]), jawFraction, jawBefore)
    let legacyHalf = reduction(legacySlimmed(faceFrame, amount: 0.5, face: faceBox), jawFraction, jawBefore)
    let legacyFullSlim = reduction(legacySlimmed(faceFrame, amount: 1, face: faceBox), jawFraction, jawBefore)
    let eyeChange = reduction(CameraRetouch.slimmedFace(faceFrame, amount: 1, faces: [faceBox]), eyeFraction, eyesBefore)
    guard let mouthBefore = mouthWidth(faceFrame),
          let mouthAfter = mouthWidth(CameraRetouch.slimmedFace(faceFrame, amount: 1, faces: [faceBox])) else {
        expect(false, "slimming check finds the mouth corners")
        return
    }
    let mouthChange = (mouthAfter - mouthBefore) / mouthBefore * 100
    print("  瘦脸 jaw width reduction 0.5 / 1.0: legacy \(formatted(legacyHalf))% / \(formatted(legacyFullSlim))% → \(formatted(newHalf))% / \(formatted(newFull))% (at 1.0 the eye line moves \(formatted(eyeChange))%, the mouth corners \(formatted(mouthChange))%)")
    expect(newFull >= 7 && newFull <= 16, "full slimming narrows the jaw noticeably but plausibly (\(formatted(newFull))%)")
    expect(newFull > legacyFullSlim * 1.5, "slimming is clearly stronger than before (\(formatted(legacyFullSlim))% → \(formatted(newFull))%)")
    expect(newHalf > 2 && newHalf < newFull, "half slimming sits in between (\(formatted(newHalf))%)")
    expect(abs(eyeChange) < newFull / 2, "slimming works on the jaw, not the whole face (eye line \(formatted(eyeChange))%)")
    // A squeezed or stretched mouth is what gives a face filter away.
    expect(abs(mouthChange) < 3, "slimming leaves the mouth its own width (\(formatted(mouthChange))%)")
}

// MARK: - The code these checks compare against

/// The matte before the rework: Vision's mask stretched to the frame plus a 2px blur.
private func legacyUpsampledMask(_ lowRes: CIImage, extent: CGRect) -> CIImage {
    lowRes
        .transformed(by: CGAffineTransform(
            scaleX: extent.width / max(1, lowRes.extent.width),
            y: extent.height / max(1, lowRes.extent.height)
        ))
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2])
        .cropped(to: extent)
}

private func legacySmoothedSkin(_ image: CIImage, amount: Double) -> CIImage {
    let extent = image.extent
    let radius = max(1, min(extent.width, extent.height) * 0.012) * (0.5 + amount)
    let blurred = image
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
        .cropped(to: extent)
    let blended = blurred
        .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.15 + 0.7 * amount)])
        .applyingFilter("CISourceOverCompositing", parameters: [kCIInputBackgroundImageKey: image])
        .cropped(to: extent)
    return blended
        .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: radius * 0.6, kCIInputIntensityKey: 0.25 * amount])
        .cropped(to: extent)
}

private func legacyWhitened(_ image: CIImage, amount: Double) -> CIImage {
    image
        .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.35 * amount])
        .applyingFilter(
            "CIColorControls",
            parameters: [
                kCIInputBrightnessKey: 0.05 * amount,
                kCIInputSaturationKey: 1 - 0.12 * amount,
                kCIInputContrastKey: 1 - 0.05 * amount
            ]
        )
        .applyingFilter("CIHighlightShadowAdjust", parameters: ["inputShadowAmount": 0.35 * amount, "inputHighlightAmount": 1])
        .cropped(to: image.extent)
}

private func legacySlimmed(_ image: CIImage, amount: Double, face: CGRect) -> CIImage {
    let radius = max(8, face.width * 0.55)
    let centerY = face.midY - face.height * 0.12
    var result = image
    for centerX in [face.minX + face.width * 0.06, face.maxX - face.width * 0.06] {
        result = result.applyingFilter(
            "CIBumpDistortion",
            parameters: [
                kCIInputCenterKey: CIVector(x: centerX, y: centerY),
                kCIInputRadiusKey: radius,
                kCIInputScaleKey: -0.28 * amount
            ]
        )
    }
    return result.cropped(to: image.extent)
}

// MARK: - Measurement helpers

/// An 8-bit RGBA snapshot addressed in Core Image coordinates (origin bottom-left).
private struct Bitmap {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    func pixel(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double) {
        let column = min(max(0, x), width - 1)
        let row = height - 1 - min(max(0, y), height - 1)
        let offset = (row * width + column) * 4
        return (Double(bytes[offset]), Double(bytes[offset + 1]), Double(bytes[offset + 2]))
    }

    /// Red channel as 0…1 — for masks.
    func value(_ x: Int, _ y: Int) -> Double {
        pixel(x, y).r / 255
    }

    func luma(_ x: Int, _ y: Int) -> Double {
        let p = pixel(x, y)
        return 0.299 * p.r + 0.587 * p.g + 0.114 * p.b
    }
}

/// `linear` reads coverage values back unchanged (for masks); otherwise sRGB.
private func snapshot(_ image: CIImage, context: CIContext, linear: Bool = false) -> Bitmap? {
    guard let space = CGColorSpace(name: linear ? CGColorSpace.linearSRGB : CGColorSpace.sRGB),
          let cgImage = context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: space) else {
        return nil
    }
    return bitmap(of: cgImage, space: space)
}

private func bitmap(of image: CGImage) -> Bitmap? {
    bitmap(of: image, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB())
}

private func bitmap(of image: CGImage, space: CGColorSpace) -> Bitmap? {
    let width = image.width
    let height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return drawn ? Bitmap(width: width, height: height, bytes: bytes) : nil
}

/// An opaque sRGB image; `pixel` is called with Core Image coordinates (y up).
private func syntheticImage(width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CIImage {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for row in 0..<height {
        for x in 0..<width {
            let (r, g, b) = pixel(x, height - 1 - row)
            let offset = (row * width + x) * 4
            bytes[offset] = r
            bytes[offset + 1] = g
            bytes[offset + 2] = b
        }
    }
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let provider = CGDataProvider(data: Data(bytes) as CFData),
          let image = CGImage(
              width: width,
              height: height,
              bitsPerComponent: 8,
              bitsPerPixel: 32,
              bytesPerRow: width * 4,
              space: space,
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
              provider: provider,
              decode: nil,
              shouldInterpolate: false,
              intent: .defaultIntent
          ) else {
        return CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return CIImage(cgImage: image)
}

/// A coverage mask, tagged as non-colour data so Core Image never linearises it.
private func syntheticMask(width: Int, height: Int, value: (Int, Int) -> Double) -> CIImage {
    var bytes = [UInt8](repeating: 0, count: width * height)
    for row in 0..<height {
        for x in 0..<width {
            bytes[row * width + x] = UInt8((min(max(value(x, height - 1 - row), 0), 1) * 255).rounded())
        }
    }
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let image = CGImage(
              width: width,
              height: height,
              bitsPerComponent: 8,
              bitsPerPixel: 8,
              bytesPerRow: width,
              space: CGColorSpaceCreateDeviceGray(),
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
              provider: provider,
              decode: nil,
              shouldInterpolate: false,
              intent: .defaultIntent
          ) else {
        return CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return CIImage(cgImage: image, options: [.colorSpace: NSNull()])
}

private func mixed(
    _ foreground: (r: Double, g: Double, b: Double),
    _ background: (r: Double, g: Double, b: Double),
    coverage: Double
) -> (UInt8, UInt8, UInt8) {
    byteTriple((
        foreground.r * coverage + background.r * (1 - coverage),
        foreground.g * coverage + background.g * (1 - coverage),
        foreground.b * coverage + background.b * (1 - coverage)
    ))
}

private func byteTriple(_ color: (r: Double, g: Double, b: Double)) -> (UInt8, UInt8, UInt8) {
    func byte(_ value: Double) -> UInt8 { UInt8(min(max(value, 0), 255).rounded()) }
    return (byte(color.r), byte(color.g), byte(color.b))
}

/// Sub-pixel position where `values` first passes through `level` (or last, scanning
/// from the end).
private func crossing(_ level: Double, in values: [Double], fromEnd: Bool = false) -> Double? {
    let indices = Array(1..<values.count)
    for index in (fromEnd ? indices.reversed() : indices) {
        let previous = values[index - 1]
        let current = values[index]
        guard (previous - level) * (current - level) <= 0, previous != current else { continue }
        return Double(index - 1) + (previous - level) / (previous - current)
    }
    return nil
}

/// 10–90% width of a falling edge, and how far its 50% point sits from `trueEdge`
/// (pixel index `i` covers `[i, i + 1)`, so its centre is `i + 0.5`).
private func edgeTransition(_ values: [Double], trueEdge: Double) -> (width: Double, offset: Double)? {
    guard let high = crossing(0.9, in: values),
          let low = crossing(0.1, in: values),
          let middle = crossing(0.5, in: values) else { return nil }
    return (low - high, middle + 0.5 - trueEdge)
}

private func lumaDeviation(_ bitmap: Bitmap, x: Range<Int>, y: Range<Int>) -> Double {
    var values: [Double] = []
    for row in y {
        for column in x {
            values.append(bitmap.luma(column, row))
        }
    }
    return standardDeviation(values)
}

private func standardDeviation(_ values: [Double]) -> Double {
    guard values.count > 1 else { return 0 }
    let mean = values.reduce(0, +) / Double(values.count)
    let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
    return variance.squareRoot()
}

private func formatted(_ value: Double) -> String {
    String(format: "%.1f", value)
}

private func fillChecker(
    _ pixelBuffer: CVPixelBuffer,
    x originX: Int,
    y originY: Int,
    width blockWidth: Int,
    height blockHeight: Int,
    base: (r: Int, g: Int, b: Int),
    amplitude: Int
) {
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    func byte(_ value: Int) -> UInt8 { UInt8(min(max(value, 0), 255)) }
    for y in originY..<(originY + blockHeight) {
        let row = baseAddress.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        for x in originX..<(originX + blockWidth) {
            let bump = (x / 2 + y / 2) % 2 == 0 ? amplitude : -amplitude
            let offset = x * 4
            row[offset] = byte(base.b + bump)
            row[offset + 1] = byte(base.g + bump)
            row[offset + 2] = byte(base.r + bump)
            row[offset + 3] = 255
        }
    }
}

private func fillBlock(
    _ pixelBuffer: CVPixelBuffer,
    x originX: Int,
    y originY: Int,
    width blockWidth: Int,
    height blockHeight: Int,
    color: (r: UInt8, g: UInt8, b: UInt8)
) {
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    for y in originY..<(originY + blockHeight) {
        let row = baseAddress.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        for x in originX..<(originX + blockWidth) {
            let offset = x * 4
            row[offset] = color.b
            row[offset + 1] = color.g
            row[offset + 2] = color.r
            row[offset + 3] = 255
        }
    }
}

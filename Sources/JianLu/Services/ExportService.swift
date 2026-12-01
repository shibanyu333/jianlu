import AVFoundation
import Foundation
import JianLuCore

enum ExportServiceError: LocalizedError {
    case cannotCreateExportSession
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .cannotCreateExportSession:
            tr("无法创建导出任务。", "Could not create the export session.")
        case .exportFailed(let message):
            tr("导出失败：", "Export failed: ") + message
        }
    }
}

@MainActor
enum ExportService {
    static func export(
        project: RecordingProject,
        prefix: String = "export",
        directory: URL? = nil,
        onProgress: ((Double) -> Void)? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        let build = try await ProjectVideoCompositionBuilder.build(project: project)
        try Task.checkCancellation()
        guard let exportSession = AVAssetExportSession(asset: build.composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw ExportServiceError.cannotCreateExportSession
        }
        let outputURL = try RecordingFileStore.makeRecordingURL(
            prefix: prefix,
            directoryPath: directory?.path ?? project.preferences.recordingDirectoryPath
        )
        exportSession.videoComposition = build.videoComposition
        exportSession.shouldOptimizeForNetworkUse = true

        let progressTask = onProgress.map { report in
            Task {
                for await state in exportSession.states(updateInterval: 0.25) {
                    guard !Task.isCancelled else { return }
                    if case .exporting(let progress) = state {
                        report(progress.fractionCompleted)
                    }
                }
            }
        }
        defer { progressTask?.cancel() }

        do {
            try await exportSession.export(to: outputURL, as: .mov)
            try Task.checkCancellation()
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            try Task.checkCancellation()
            throw ExportServiceError.exportFailed(error.localizedDescription)
        }
    }
}

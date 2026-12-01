import AVFoundation
import Combine
import JianLuCore

@MainActor
final class EditorPlayback: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var playhead: TimeInterval = 0
    @Published private(set) var isLoaded = false
    @Published private(set) var errorMessage: String?

    private var timeline: EditTimeline?
    private var observer: Any?

    var currentTime: TimeInterval {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : playhead
    }

    func load(project: RecordingProject, url: URL) async {
        let previousTime = currentTime
        let destination = position(in: project.timeline, from: previousTime)
        let resume = player.rate != 0
        player.pause()
        isLoaded = false
        errorMessage = nil

        do {
            let item: AVPlayerItem
            let mediaURL = FileManager.default.fileExists(atPath: url.path) ? url : project.screenRecordingURL
            if mediaURL == project.screenRecordingURL && project.needsRenderedPreview {
                // The source movie includes deleted and paused ranges. Play the edit
                // directly without encoding another movie.
                let build = try await ProjectVideoCompositionBuilder.build(project: project)
                item = AVPlayerItem(asset: build.composition)
                item.videoComposition = build.videoComposition
            } else {
                let asset = AVURLAsset(url: mediaURL)
                guard try await asset.load(.isPlayable) else { throw CocoaError(.fileReadCorruptFile) }
                item = AVPlayerItem(asset: asset)
            }
            try Task.checkCancellation()
            player.replaceCurrentItem(with: item)
            timeline = project.timeline
            if destination > 0 {
                await player.seek(to: CMTime(seconds: destination, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            try Task.checkCancellation()
            playhead = currentTime
            isLoaded = true
            if observer == nil {
                observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.isLoaded else { return }
                        self.playhead = self.currentTime
                    }
                }
            }
            if resume { player.play() }
        } catch {
            guard !Task.isCancelled else { return }
            player.replaceCurrentItem(with: nil)
            errorMessage = error.localizedDescription
        }
    }

    /// Keep the frame under the playhead when an earlier clip is removed.
    /// If that frame itself was cut, land at the cut.
    private func position(in next: EditTimeline, from time: TimeInterval) -> TimeInterval {
        guard let timeline, timeline != next,
              let source = timeline.sourceTime(forExportTime: min(time, timeline.totalExportDuration)) else {
            return min(time, next.totalExportDuration)
        }
        if let position = next.exportTime(forSourceTime: source) { return position }
        if let following = next.segments.first(where: { $0.sourceStart >= source }) {
            return next.exportTime(forSourceTime: following.sourceStart) ?? 0
        }
        return next.totalExportDuration
    }

    func close() {
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        timeline = nil
        playhead = 0
        isLoaded = false
    }
}

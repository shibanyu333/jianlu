import AVKit
import JianLuCore
import SwiftUI

struct EditorView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var playback = EditorPlayback()
    @State private var selectedSegmentID: UUID?

    let project: RecordingProject

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("剪辑", "Edit"))
                        .font(.title2.weight(.semibold))
                    Text(project.screenRecordingURL.lastPathComponent)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    appState.openCurrentVideo(for: project)
                } label: {
                    Label(tr("打开当前视频", "Open video"), systemImage: "play.rectangle")
                }
                .disabled(appState.isRenderingPreview(for: project) || appState.activeExportProjectID == project.id)
                Button {
                    appState.exportProject(project.id)
                } label: {
                    Label(tr("导出成片", "Export"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.isExporting)
            }

            if let previewMessage = appState.previewMessage(for: project) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .opacity(appState.isRenderingPreview(for: project) ? 1 : 0)
                    Text(previewMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if appState.activeExportProjectID == project.id {
                HStack(spacing: 10) {
                    ProgressView(value: appState.exportProgress)
                        .frame(width: 180)
                    Text(tr("正在导出成片 ", "Exporting ") + "\(Int(appState.exportProgress * 100))%")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button {
                        appState.cancelExportIntent(for: project.id)
                    } label: {
                        Label(appState.isCancellingExport ? tr("正在取消", "Cancelling…") : tr("取消导出", "Cancel export"), systemImage: "xmark.circle")
                    }
                    .disabled(appState.isCancellingExport)
                }
            }

            // The player owns whatever height the pane has left; the controls below keep
            // their intrinsic size so they never get squeezed out of the workspace.
            PlayerPreview(player: playback.player)
                .frame(minHeight: 200, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 8) {
                if let error = playback.errorMessage {
                    Text(tr("无法播放剪辑预览：", "Could not play the edit: ") + error)
                        .font(.callout)
                }
                HStack {
                    Text(tr("播放头：", "Playhead: ") + Duration.seconds(playback.playhead).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1, fractionalSecondsLength: 1))))
                        .monospacedDigit()
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        appState.restoreTimeline(project.id)
                    } label: {
                        Label(tr("撤销剪辑", "Undo edit"), systemImage: "arrow.uturn.backward")
                    }
                    .labelStyle(.iconOnly)
                    .help(tr("撤销剪辑 (⌘Z)", "Undo edit (⌘Z)"))
                    .disabled(!appState.canUndoEdit(project.id))
                    Button {
                        playback.player.pause()
                        appState.splitProject(project.id, atExportTime: playback.currentTime)
                    } label: {
                        Label(tr("分割", "Split"), systemImage: "scissors")
                    }
                    .disabled(appState.isExporting || !playback.isLoaded || !project.timeline.canSplit(atExportTime: playback.playhead))
                    Button {
                        if let selectedSegmentID {
                            appState.deleteSegment(selectedSegmentID, in: project.id)
                        }
                    } label: {
                        Label(tr("删除选中片段", "Delete clip"), systemImage: "trash")
                    }
                    .disabled(appState.isExporting || project.timeline.segments.count <= 1 || selectedSegmentID == nil)
                }
            }

            SegmentStripView(segments: project.timeline.segments, selectedSegmentID: $selectedSegmentID) { segment in
                if playback.isLoaded, let start = project.timeline.exportTime(forSourceTime: segment.sourceStart) {
                    playback.player.pause()
                    playback.player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }

            if let exportMessage = appState.exportMessage(for: project) {
                Text(exportMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: PreviewSource(url: appState.previewURL(for: project), timeline: project.timeline)) {
            await playback.load(project: project, url: appState.previewURL(for: project))
        }
        .focusedSceneValue(\.editingProjectID, project.id)
        .onDisappear { playback.close() }
        .onAppear {
            ensureSelectedSegment()
        }
        .onChange(of: project.id) { _, _ in
            selectedSegmentID = project.timeline.segments.first?.id
        }
        .onChange(of: project.timeline.segments) { _, _ in
            ensureSelectedSegment()
        }
    }

    private func ensureSelectedSegment() {
        guard let selectedSegmentID,
              project.timeline.segments.contains(where: { $0.id == selectedSegmentID }) else {
            self.selectedSegmentID = project.timeline.segments.first?.id
            return
        }
    }
}

private struct PreviewSource: Equatable {
    let url: URL
    let timeline: EditTimeline
}

private struct PlayerPreview: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFrameSteppingButtons = true
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

private struct SegmentStripView: View {
    let segments: [EditSegment]
    @Binding var selectedSegmentID: UUID?
    let onSelect: (EditSegment) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(segments) { segment in
                    Button {
                        selectedSegmentID = segment.id
                        onSelect(segment)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(segment.duration.formatted(.number.precision(.fractionLength(0...1))) + tr(" 秒", "s"))
                                .font(.caption.weight(.medium))
                            Text("\(segment.sourceStart, format: .number.precision(.fractionLength(0...1)))–\(segment.sourceEnd, format: .number.precision(.fractionLength(0...1)))")
                                .font(.caption2)
                                .foregroundStyle(selectedSegmentID == segment.id ? .white.opacity(0.82) : .secondary)
                        }
                        .padding(8)
                        .frame(minWidth: 64, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(selectedSegmentID == segment.id ? .white : .primary)
                    .background(
                        selectedSegmentID == segment.id ? Color.accentColor : Color.accentColor.opacity(0.16),
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                }
            }
        }
    }
}

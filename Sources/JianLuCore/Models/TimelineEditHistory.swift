/// Timeline snapshots keep segment IDs as well as their source ranges, so undoing a
/// deletion restores the exact clip. One history belongs to one recording.
public struct TimelineEditHistory {
    private var previous: [EditTimeline] = []
    private var next: [EditTimeline] = []
    public init() {}

    public var canUndo: Bool { !previous.isEmpty }
    public var canRedo: Bool { !next.isEmpty }

    public mutating func record(_ before: EditTimeline) {
        if previous.count == 50 { previous.removeFirst() }
        previous.append(before)
        next.removeAll()
    }

    public mutating func undo(current: EditTimeline) -> EditTimeline? {
        guard let restored = previous.popLast() else { return nil }
        next.append(current)
        return restored
    }

    public mutating func redo(current: EditTimeline) -> EditTimeline? {
        guard let restored = next.popLast() else { return nil }
        previous.append(current)
        return restored
    }
}

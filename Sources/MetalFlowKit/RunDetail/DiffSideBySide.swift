import Foundation

/// One row of the side-by-side view. A nil side is an empty cell.
struct SideBySideRow: Equatable {
    let left: DiffLine?
    let right: DiffLine?
}

extension DiffFiles {
    /// A hunk as side-by-side rows: a context line fills both sides, a run of removed lines is paired row by row with
    /// the added run that follows it, and the longer run's extra lines leave the other side empty. An added run with no
    /// removed run before it sits on the right alone.
    static func sideBySide(_ hunk: DiffHunk) -> [SideBySideRow] {
        var rows: [SideBySideRow] = []
        var removed: [DiffLine] = []
        var added: [DiffLine] = []
        func flush() {
            for index in 0..<max(removed.count, added.count) {
                rows.append(SideBySideRow(left: index < removed.count ? removed[index] : nil,
                                          right: index < added.count ? added[index] : nil))
            }
            removed = []
            added = []
        }
        for line in hunk.lines {
            switch line.kind {
            case .context:
                flush()
                rows.append(SideBySideRow(left: line, right: line))
            case .removed:
                // Removed lines after an added run start a new pair group.
                if !added.isEmpty { flush() }
                removed.append(line)
            case .added:
                added.append(line)
            }
        }
        flush()
        return rows
    }
}

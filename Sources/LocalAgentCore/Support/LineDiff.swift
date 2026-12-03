import Foundation

/// Minimal unified diff (LCS over lines) for approval previews of edits.
public enum LineDiff {
    public static func unified(old: String, new: String, path: String, context: Int = 3) -> String {
        let a = old.components(separatedBy: "\n")
        let b = new.components(separatedBy: "\n")
        // Guard against quadratic blow-up on huge files.
        guard a.count * b.count <= 4_000_000 else {
            return "--- \(path)\n+++ \(path)\n(file too large for a line diff: \(a.count) → \(b.count) lines)"
        }
        let ops = diff(a, b)
        guard ops.contains(where: { if case .same = $0 { return false } else { return true } }) else {
            return "(no changes)"
        }

        var lines: [String] = ["--- \(path)", "+++ \(path)"]
        // Group into hunks with `context` lines around changes.
        var index = 0
        while index < ops.count {
            guard let changeStart = ops[index...].firstIndex(where: { if case .same = $0 { return false } else { return true } })
            else { break }
            let hunkStart = max(changeStart - context, index)
            var hunkEnd = changeStart
            var sameRun = 0
            var cursor = changeStart
            while cursor < ops.count {
                if case .same = ops[cursor] {
                    sameRun += 1
                    if sameRun > context * 2 { break }
                } else {
                    sameRun = 0
                    hunkEnd = cursor
                }
                cursor += 1
            }
            let end = min(hunkEnd + context, ops.count - 1)
            let (oldStart, newStart) = positions(ops, upTo: hunkStart)
            var oldCount = 0
            var newCount = 0
            var body: [String] = []
            for op in ops[hunkStart...end] {
                switch op {
                case .same(let line): body.append(" " + line); oldCount += 1; newCount += 1
                case .removed(let line): body.append("-" + line); oldCount += 1
                case .added(let line): body.append("+" + line); newCount += 1
                }
            }
            lines.append("@@ -\(oldStart + 1),\(oldCount) +\(newStart + 1),\(newCount) @@")
            lines += body
            index = end + 1
        }
        return lines.joined(separator: "\n")
    }

    enum Op: Equatable {
        case same(String), removed(String), added(String)
    }

    static func positions(_ ops: [Op], upTo end: Int) -> (Int, Int) {
        var old = 0
        var new = 0
        for op in ops[..<end] {
            switch op {
            case .same: old += 1; new += 1
            case .removed: old += 1
            case .added: new += 1
            }
        }
        return (old, new)
    }

    static func diff(_ a: [String], _ b: [String]) -> [Op] {
        let n = a.count
        let m = b.count
        var lcs = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var ops: [Op] = []
        var i = 0
        var j = 0
        while i < n && j < m {
            if a[i] == b[j] {
                ops.append(.same(a[i])); i += 1; j += 1
            } else if lcs[i + 1][j] >= lcs[i][j + 1] {
                ops.append(.removed(a[i])); i += 1
            } else {
                ops.append(.added(b[j])); j += 1
            }
        }
        while i < n { ops.append(.removed(a[i])); i += 1 }
        while j < m { ops.append(.added(b[j])); j += 1 }
        return ops
    }
}

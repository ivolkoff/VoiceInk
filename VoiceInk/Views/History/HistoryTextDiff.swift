import Foundation

struct HistoryDiffLine: Equatable {
    enum Kind { case same, removed, added }
    let kind: Kind
    let text: String
}

enum HistoryTextDiff {
    static func lines(original: String, enhanced: String) -> [HistoryDiffLine] {
        // Split without dropping empty lines, including a final line break.
        let before = original.components(separatedBy: "\n")
        let after = enhanced.components(separatedBy: "\n")
        let difference = after.difference(from: before)
        var removed = Set<Int>()
        var added = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var result: [HistoryDiffLine] = []
        var left = 0
        var right = 0
        while left < before.count || right < after.count {
            if left < before.count, removed.contains(left) {
                result.append(.init(kind: .removed, text: before[left]))
                left += 1
            } else if right < after.count, added.contains(right) {
                result.append(.init(kind: .added, text: after[right]))
                right += 1
            } else if left < before.count, right < after.count {
                result.append(.init(kind: .same, text: before[left]))
                left += 1
                right += 1
            } else {
                break
            }
        }
        return result
    }
}

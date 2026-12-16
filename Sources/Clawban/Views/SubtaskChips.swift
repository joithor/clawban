import SwiftUI

/// The chips that show a card's place in a parent/subtask tree: "↳ PLA-1591" on a subtask, and the subtasks' progress
/// on a parent. Both are plain values from `CardRelations` (computed once per board), so a card does no lookups.
struct SubtaskChips: View {
    var relations: CardRelations

    var body: some View {
        if let parent = relations.parent { ParentChip(parent: parent) }
        if relations.hasChildren { SubtaskProgressChip(rollup: relations.rollup, count: relations.children.count) }
    }
}

/// "↳ PLA-1591": this card is a subtask. Selects the parent card when it's on the board; otherwise it only names it.
struct ParentChip: View {
    @Environment(AppStore.self) private var store
    var parent: CardRelations.Parent

    var body: some View {
        let label = "↳ " + (parent.identifier ?? String((parent.title ?? "parent").prefix(22)))
        if let id = parent.cardID {
            Button { store.selectedCardID = id } label: {
                Chip(text: label, mono: parent.identifier != nil)
            }
            .buttonStyle(.plain)
            .help("Subtask of \(parent.title ?? parent.label). Click to select it.")
        } else {
            Chip(text: label, mono: true)
                .help("Subtask of \(parent.label), which isn't on this board")
        }
    }
}

/// "3 subtasks · 1 done" with a small bar: the parent's rollup from its subtasks' columns.
struct SubtaskProgressChip: View {
    var rollup: SubtaskRollup
    /// Subtasks on the board, canceled ones included.
    var count: Int

    private var tint: Color { Theme.textDim }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: rollup.isComplete ? "checklist.checked" : "checklist").font(.system(size: 9, weight: .semibold))
            Text(rollup.summary).font(.system(size: 11, weight: .medium))
            ProgressBar(done: rollup.done, started: rollup.inProgress, total: rollup.total, tint: tint)
                .frame(width: 26, height: 3)
        }
        .lineLimit(1)
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(tint.opacity(0.3), lineWidth: 0.5))
        .help("\(count) subtask\(count == 1 ? "" : "s") on this board: \(rollup.done) done, \(rollup.inProgress) in progress"
              + (rollup.canceled > 0 ? ", \(rollup.canceled) canceled" : ""))
    }
}

/// A thin segmented bar: done solid, in progress half-lit, the rest empty.
private struct ProgressBar: View {
    var done: Int
    var started: Int
    var total: Int
    var tint: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let t = CGFloat(max(total, 1))
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.18))
                Capsule().fill(tint.opacity(0.45)).frame(width: w * CGFloat(min(done + started, total)) / t)
                Capsule().fill(tint).frame(width: w * CGFloat(done) / t)
            }
        }
    }
}

import SwiftUI

/// A card's title on the board. Hovering the card shows a status menu and a pencil over the end of the title;
/// the pencil turns the title into a text field in place. Return or a click elsewhere saves, Esc cancels.
struct CardTitle: View {
    @Environment(AppStore.self) private var store
    @Environment(\.rowHovered) private var hovered
    var card: Card
    var board: Board
    var isDone: Bool

    /// Non-nil while editing: the store to save to. Captured at the start because a canvas that goes hidden swaps
    /// its environment's store for a frozen copy, and the edit must not be saved there.
    @State private var editing: AppStore?

    private var color: Color { isDone ? Theme.textDim : Theme.text }

    var body: some View {
        Group {
            if editing != nil { editor } else { label }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(color)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
            if hovered && editing == nil { controls }
        }
    }

    private var label: some View {
        Group {
            if let l = card.linearIssue {
                Text("\(Text(l.identifier).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.textFaint))  \(Text(card.title))")
            } else {
                Text(card.title)
            }
        }
        .lineLimit(3)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var editor: some View {
        InlineNameField(placeholder: "Card title", name: card.title, lines: 6, onEnd: finish)
            .padding(.vertical, -3)  // The text stays where the title was, so the card doesn't grow or shift.
            .padding(.leading, -5)
    }

    private var controls: some View {
        let column = board.columns.first { $0.id == card.columnID }
        return HStack(spacing: 0) {
            Button {
                MenuChoice.popUp(MenuChoice.statuses(card, board) { id in
                    withAnimation(Theme.springy) { store.moveCard(card.id, toColumn: id, byUser: true) }
                })
            } label: {
                HStack(spacing: 4) {
                    Circle().fill(column.map(Theme.accent(for:)) ?? Theme.textFaint).frame(width: 7, height: 7)
                    MenuChevron()
                }
                .padding(.horizontal, 6)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Status: \(column?.name ?? "None")")
            .accessibilityLabel("Change status")
            HeaderIconButton(symbol: "pencil", help: "Edit title", action: begin)
                .accessibilityLabel("Edit title")
        }
        .background(Theme.cardHover, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairlineStrong, lineWidth: 1))
        .fixedSize()
        .offset(x: 3, y: -4)
    }

    private func begin() {
        store.editingTitleCardID = card.id
        editing = store
    }

    private func finish(_ title: String?) {
        guard let target = editing else { return }
        editing = nil
        if target.editingTitleCardID == card.id { target.editingTitleCardID = nil }
        if let title { target.renameCard(card.id, to: title) }
    }
}

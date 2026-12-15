import SwiftUI

/// The toolbar's Canvas button: opens the board's Vitalize canvas in the browser (a menu when it has several),
/// and links or unlinks canvases.
struct BoardCanvasButton: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var link: () -> Void

    var body: some View {
        let list = board.linkedCanvases
        let local = board.boardCanvases
        Menu {
            if !local.isEmpty {
                Button { withAnimation(Theme.springy) { store.openMatePanel(for: board.id, tab: .canvas) } } label: {
                    Label("Show the Mate's Canvas", systemImage: "rectangle.on.rectangle.angled")
                }
                if !list.isEmpty { Divider() }
            }
            ForEach(list) { c in
                Button { NSWorkspace.shared.open(c.url) } label: { Label(c.title, systemImage: "safari") }
            }
            if !list.isEmpty { Divider() }
            Button("Link Canvas…", action: link)
            if !list.isEmpty {
                Menu("Copy Link") {
                    ForEach(list) { c in
                        Button(c.title) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(c.url.absoluteString, forType: .string)
                        }
                    }
                }
                Menu("Unlink") {
                    ForEach(list) { c in Button(c.title) { store.unlinkCanvas(id: c.id, from: board.id) } }
                }
            }
        } label: {
            Label("Canvas", systemImage: list.isEmpty && local.isEmpty ? "rectangle.on.rectangle" : "rectangle.on.rectangle.fill")
        } primaryAction: {
            if !local.isEmpty {
                withAnimation(Theme.springy) { store.openMatePanel(for: board.id, tab: .canvas) }
            } else if let first = list.first { NSWorkspace.shared.open(first.url) } else { link() }
        }
        .help(list.isEmpty ? "Link a Vitalize canvas to track this board"
                           : "Open the board's canvas in the browser (\(list.map(\.title).joined(separator: ", ")))")
    }
}

/// The board's canvases in the stats bar: one click opens each in the browser.
struct BoardCanvasChips: View {
    var board: Board
    var body: some View {
        ForEach(board.linkedCanvases) { c in
            Button { NSWorkspace.shared.open(c.url) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.on.rectangle.fill").foregroundStyle(Theme.indigo)
                    Text(c.title).foregroundStyle(Theme.text).lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .help("Open this canvas in the browser: \(c.url.absoluteString)")
        }
    }
}

/// "Link Canvas…": paste a Studio canvas link or id.
struct LinkCanvasSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var boardID: UUID
    @State private var text = ""
    @State private var title = ""
    @FocusState private var focused: Bool

    private var parsed: String? { LinkedCanvas.parseID(text) }
    private var board: Board? { store.board(boardID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Link Canvas", systemImage: "rectangle.on.rectangle")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text("A Vitalize canvas that tracks this board. It shows in the toolbar and the stats bar, and the mate "
                 + "and the board's agents are told about it so they can read and update it.")
                .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                .fixedSize(horizontal: false, vertical: true)
            TextField("https://studio.vitalize.build/c/…", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
            TextField("Title (optional)", text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            if !text.trimmingCharacters(in: .whitespaces).isEmpty && parsed == nil {
                Text("That isn't a Studio canvas link or id.").font(.system(size: 11)).foregroundStyle(Theme.red)
            }
            if let board, !board.linkedCanvases.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Linked").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textFaint)
                    ForEach(board.linkedCanvases) { c in
                        HStack {
                            Text(c.title).foregroundStyle(Theme.text)
                            Text(c.id).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textFaint)
                            Spacer()
                            Button { store.unlinkCanvas(id: c.id, from: boardID) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain).foregroundStyle(Theme.textDim)
                                .help("Unlink")
                        }
                        .font(.system(size: 12))
                    }
                }
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(CardButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Link") { save() }
                    .buttonStyle(CardButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(parsed == nil)
            }
        }
        .padding(18)
        .frame(width: 480)
        .background(Theme.column)
        .onAppear { focused = true }
    }

    private func save() {
        guard let id = parsed else { return }
        store.linkCanvas(id: id, title: title, to: boardID)
        dismiss()
    }
}

import SwiftUI

/// "Canvas" in the board's ⋯ menu: shows the mate's canvas, opens the linked ones in the browser, and links
/// or unlinks them.
struct BoardCanvasMenu: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var link: () -> Void

    var body: some View {
        let list = board.linkedCanvases
        let local = board.boardCanvases
        if list.isEmpty && local.isEmpty {
            Button(action: link) { Label("Link Canvas…", systemImage: "rectangle.on.rectangle") }
        } else {
            Menu {
                if !local.isEmpty {
                    Button("Show the Mate's Canvas") { withAnimation(Theme.springy) { store.openMatePanel(for: board.id, tab: .canvas) } }
                    Divider()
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
                Label("Canvas", systemImage: "rectangle.on.rectangle")
            }
        }
    }
}

/// The board's canvases in the next bar: one click opens each in the browser.
struct BoardCanvasChips: View {
    var board: Board
    var body: some View {
        ForEach(board.linkedCanvases) { c in
            Button { NSWorkspace.shared.open(c.url) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.on.rectangle.fill").foregroundStyle(Theme.textFaint)
                    Text(c.title).foregroundStyle(Theme.textDim).lineLimit(1)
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
            SheetHeader(title: "Link Canvas", systemImage: "rectangle.on.rectangle",
                        subtitle: "Paste a Vitalize canvas to use as this board's status page. It shows in the bar "
                            + "above the columns, and the board's agents can read and update it.")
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

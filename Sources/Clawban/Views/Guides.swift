import SwiftUI

/// The title and one-line explanation at the top of every sheet, so a form says what it's for before asking anything.
struct SheetHeader: View {
    var title: String
    var systemImage: String
    var subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A "?" in the board toolbar that names every button next to it, for anyone who doesn't know the icons yet.
/// It opens on its own the first time a board is shown.
struct ToolbarGuideButton: View {
    var board: Board
    var hasPRButton: Bool
    @AppStorage("toolbarGuideSeen") private var seen = false
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: { Label("What do these buttons do?", systemImage: "questionmark.circle") }
            .help("What do these buttons do?")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                ToolbarGuide(board: board, hasPRButton: hasPRButton)
            }
            .task {
                guard !seen else { return }
                seen = true
                // Wait for the window to settle so the popover has somewhere to anchor.
                try? await Task.sleep(for: .milliseconds(600))
                open = true
            }
    }
}

struct ToolbarGuide: View {
    var board: Board
    var hasPRButton: Bool

    private struct Row: Identifiable {
        var icon: String
        var name: String
        var detail: String
        var id: String { name }
    }

    private var rows: [Row] {
        var r: [Row] = [
            Row(icon: "slider.horizontal.3", name: "Board Settings",
                detail: "Next to the board's name. Name, icon, repo, columns, and how cards move when agents finish. ⇧⌘,"),
            Row(icon: "checkmark.circle", name: "Show Done",
                detail: "Shows or hides the Done column. Highlighted means it's showing."),
        ]
        if board.isLinear {
            r.append(Row(icon: "arrow.up.right.square", name: "Open in Linear",
                         detail: "Opens this board's team or project in Linear."))
            r.append(Row(icon: "arrow.triangle.2.circlepath", name: "Sync",
                         detail: "Pulls changes from Linear now. It also syncs every minute on its own. ⌘R"))
        }
        if board.dueToday != nil {
            r.append(Row(icon: "arrow.triangle.2.circlepath", name: "Resync",
                         detail: "Looks for tickets due that day that aren't on the board, including ones you removed."))
        }
        if hasPRButton {
            r.append(Row(icon: "arrow.triangle.pull", name: "Pull requests",
                         detail: "Every PR the board's agents opened, with reviews and checks. The number is how many are open."))
        }
        let sessionName: String = switch RuntimeRegistry.interactiveRuntime(for: board) {
        case .rex: board.rex != nil ? "New Rex Session" : "New Agent Session"
        case .t3: "New T3 Session"
        }
        r += [
            Row(icon: "rectangle.on.rectangle", name: "Canvas",
                detail: "A status page for the board. Click to open it. The arrow next to it lets you link or copy one."),
            Row(icon: "bolt.fill", name: sessionName,
                detail: "Starts a coding agent. Pick a repo, say what you want done, and it gets its own card. ⌘N"),
            Row(icon: "sailboat", name: "Mate",
                detail: "Opens a chat with the board's mate: an agent you talk to that plans the work and keeps an eye "
                    + "on the other agents. A filled sailboat means the board has one. ⌥⌘M"),
            Row(icon: "magnifyingglass", name: "Filter",
                detail: "Shows only the cards that match what you type."),
        ]
        return r
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(title: "The toolbar", systemImage: "questionmark.circle",
                        subtitle: "Hover any button to see its name. Buttons that don't fit go into the » menu.")
            VStack(alignment: .leading, spacing: 10) {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: row.icon)
                            .frame(width: 18)
                            .foregroundStyle(Theme.textDim)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text)
                            Text(row.detail).font(.system(size: 11.5)).foregroundStyle(Theme.textDim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}

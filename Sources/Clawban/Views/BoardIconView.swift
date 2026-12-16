import AppKit
import SwiftUI

/// A board's icon: its emoji, its image (GIFs animate), or else its SF Symbol; a green check while it's completed.
struct BoardIconView: View {
    @Environment(AppStore.self) private var store
    var board: Board
    var size: CGFloat = 16

    var body: some View {
        BoardIconPreview(icon: BoardCompletion.sidebarIcon(for: board), symbol: board.symbol, size: size,
                         directory: store.iconsDirectory)
    }
}

/// Renders an icon that may not be saved yet (`pendingImage` is shown instead of a stored file).
struct BoardIconPreview: View {
    var icon: BoardIcon?
    var symbol: String
    var size: CGFloat
    var directory: URL
    var pendingImage: NSImage? = nil

    var body: some View {
        Group {
            if let pendingImage {
                AnimatedImageView(image: pendingImage)
            } else {
                switch icon {
                case .emoji(let e)?:
                    Text(e).uiFont(size: size * 0.9).lineLimit(1).fixedSize()
                case .image(let name)?:
                    if let img = BoardIconCache.shared.image(name, in: directory) {
                        AnimatedImageView(image: img)
                    } else {
                        Image(systemName: symbol)
                    }
                case nil:
                    Image(systemName: symbol)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

/// NSImageView so animated GIFs play; scales proportionally inside a fixed frame.
struct AnimatedImageView: NSViewRepresentable {
    var image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.animates = true
        view.imageScaling = .scaleProportionallyUpOrDown
        view.imageFrameStyle = .none
        view.isEditable = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.image = image
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
    }
}

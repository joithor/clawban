import CoreGraphics

/// The part of a chat's transcript that is built: its tail, since a minion thread can pass 1,200 items and the
/// transcript's stack is not lazy (see `MateConversation.transcript`).
struct TranscriptWindow: Equatable {
    /// Items shown at first, and how many more each "Show earlier messages" adds.
    static let step = 120

    private(set) var limit = TranscriptWindow.step
    /// The first item shown while the user reads away from the bottom. Without it each new item would push one off
    /// the top and move the text under the reader.
    private(set) var heldID: String?

    /// Index of the first item shown, which is also how many are hidden.
    func start(in items: [TranscriptItem]) -> Int {
        let tail = max(0, items.count - limit)
        guard let heldID, let held = items.firstIndex(where: { $0.id == heldID }) else { return tail }
        return min(held, tail)
    }

    /// Keeps the current first item while the transcript grows.
    mutating func hold(in items: [TranscriptItem]) {
        let first = start(in: items)
        heldID = items.indices.contains(first) ? items[first].id : nil
    }

    /// Back to the tail.
    mutating func release() { heldID = nil }

    /// Adds a step of earlier items. Returns the item that was first, to keep it in place.
    mutating func showEarlier(in items: [TranscriptItem]) -> String? {
        let first = start(in: items)
        guard first > 0 else { return nil }
        let earlier = max(0, first - Self.step)
        limit = items.count - earlier
        heldID = items[earlier].id
        return items[first].id
    }
}

/// Whether the transcript follows its bottom.
enum TranscriptScrollPin {
    static let bottomThreshold: CGFloat = 60

    static func isAtBottom(offset: CGFloat, content: CGFloat, container: CGFloat) -> Bool {
        guard content > 0, container > 0 else { return true }
        return offset + container >= content - bottomThreshold
    }

    /// What `onScrollGeometryChange` watches: changes when the bottom comes or goes and when the content or the
    /// viewport is resized, but not on every scrolled point.
    struct Sample: Equatable {
        var atBottom: Bool
        var content: CGFloat
        var container: CGFloat

        init(offset: CGFloat, content: CGFloat, container: CGFloat) {
            atBottom = isAtBottom(offset: offset, content: content, container: container)
            self.content = content.rounded()
            self.container = container.rounded()
        }
    }

    enum Change: Equatable { case none, pin, unpin, follow }

    /// The bottom moving away because something was resized (a new card, streamed text, the inbox tray) is not the
    /// user scrolling up: a pinned transcript stays pinned and follows it.
    static func change(pinned: Bool, from old: Sample, to new: Sample) -> Change {
        if new.atBottom && !pinned { return .pin }
        guard pinned else { return .none }
        if old.content != new.content || old.container != new.container { return .follow }
        return new.atBottom ? .none : .unpin
    }
}

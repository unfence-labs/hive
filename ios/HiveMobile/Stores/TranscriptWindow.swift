import Foundation

/// The tail of a conversation the chat transcript renders, so opening or
/// re-rendering a long conversation costs one page of rows instead of the
/// whole history. Older pages load from the top on demand.
///
/// The window counts messages from the end and grows by whatever is appended,
/// so a new message never pushes a rendered one out of the top while the user
/// reads it. A prepend (a restored snapshot) or a replaced transcript (a
/// session switch) appends nothing: it stays behind the earlier-messages row.
struct TranscriptWindow: Equatable {
    static let pageSize = 50

    private(set) var tailCount = TranscriptWindow.pageSize

    func rendered(_ messages: [ChatMessage]) -> ArraySlice<ChatMessage> {
        messages.suffix(tailCount)
    }

    func hiddenCount(of messages: [ChatMessage]) -> Int {
        max(0, messages.count - tailCount)
    }

    mutating func loadEarlier() {
        tailCount += Self.pageSize
    }

    /// Extend the window down to `messages[index]`.
    mutating func reveal(index: Int, in messages: [ChatMessage]) {
        tailCount = max(tailCount, messages.count - index)
    }

    mutating func messagesChanged(from old: [ChatMessage], to new: [ChatMessage]) {
        tailCount += Self.appendedCount(from: old, to: new)
    }

    /// Messages `new` adds after the newest of `old`'s last few messages that
    /// it still contains (a refetch gives an optimistic send its server id, so
    /// `old`'s very last message may be gone).
    static func appendedCount(from old: [ChatMessage], to new: [ChatMessage]) -> Int {
        for oldIndex in old.indices.reversed().prefix(8) {
            let id = old[oldIndex].id
            guard let newIndex = new.lastIndex(where: { $0.id == id }) else { continue }
            return max(0, (new.count - newIndex) - (old.count - oldIndex))
        }
        return 0
    }
}

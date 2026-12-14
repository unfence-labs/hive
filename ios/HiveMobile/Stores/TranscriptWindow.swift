import Foundation

/// The part of a conversation the chat transcript renders, so opening or
/// re-rendering a long conversation costs one page of rows instead of the
/// whole history. Older pages load from the top on demand.
///
/// Until it is pinned, the window follows the last page, so a large delta
/// behind a stale snapshot still opens on one page. Once pinned (the user
/// touched the transcript, loaded earlier messages or revealed a find match),
/// it starts at a fixed message: rendered rows stay rendered whatever arrives,
/// including history filled in above a live message.
struct TranscriptWindow: Equatable {
    static let pageSize = 50

    /// First rendered message once pinned; nil follows the last page.
    private(set) var startId: String?

    /// A pinned start that left the transcript (session switch) falls back to
    /// the last page.
    func startIndex(in messages: [ChatMessage]) -> Int {
        if let startId, let index = messages.lastIndex(where: { $0.id == startId }) {
            return index
        }
        return max(0, messages.count - Self.pageSize)
    }

    func rendered(_ messages: [ChatMessage]) -> ArraySlice<ChatMessage> {
        messages[startIndex(in: messages)...]
    }

    /// Keep the rows rendered now, whatever arrives next.
    mutating func pin(in messages: [ChatMessage]) {
        guard !messages.isEmpty else { return }
        startId = messages[startIndex(in: messages)].id
    }

    mutating func loadEarlier(in messages: [ChatMessage]) {
        guard !messages.isEmpty else { return }
        startId = messages[max(0, startIndex(in: messages) - Self.pageSize)].id
    }

    /// Extend the window up to `messages[index]`, or just pin it when that
    /// message is already rendered.
    mutating func reveal(index: Int, in messages: [ChatMessage]) {
        startId = messages[min(index, startIndex(in: messages))].id
    }
}

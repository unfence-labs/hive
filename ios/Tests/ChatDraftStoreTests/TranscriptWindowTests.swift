import Foundation
import Testing
@testable import HiveMobileStoresCore

struct TranscriptWindowTests {
    private func message(_ id: String) -> ChatMessage {
        ChatMessage(
            id: id,
            sessionId: "session-1",
            role: .user,
            content: "Message \(id)",
            images: nil,
            toolCalls: nil,
            timestamp: "2026-01-01T00:00:00.000Z",
            cancelled: nil,
            durationMs: nil
        )
    }

    private func messages(_ range: Range<Int>) -> [ChatMessage] {
        range.map { message("m\($0)") }
    }

    @Test
    func rendersOnlyTheLastPage() {
        let history = messages(0..<120)
        let window = TranscriptWindow()

        #expect(window.rendered(history).map(\.id) == history.suffix(TranscriptWindow.pageSize).map(\.id))
        #expect(window.hiddenCount(of: history) == 120 - TranscriptWindow.pageSize)
        #expect(window.hiddenCount(of: messages(0..<10)) == 0)
    }

    @Test
    func appendedMessagesKeepTheTopRowRendered() {
        let old = messages(0..<120)
        let new = old + [message("a1"), message("a2")]
        var window = TranscriptWindow()
        let firstRendered = window.rendered(old).first?.id

        window.messagesChanged(from: old, to: new)

        #expect(window.rendered(new).first?.id == firstRendered)
        #expect(window.rendered(new).last?.id == "a2")
    }

    @Test
    func optimisticSendReplacedByServerIdCountsAsAppend() {
        let old = messages(0..<120) + [message("optimistic")]
        let new = messages(0..<120) + [message("server-user"), message("assistant")]
        var window = TranscriptWindow()
        let firstRendered = window.rendered(old).first?.id

        window.messagesChanged(from: old, to: new)

        #expect(window.rendered(new).first?.id == firstRendered)
    }

    @Test
    func restoredSnapshotBeforeLiveMessagesStaysHidden() {
        let live = [message("live")]
        let restored = messages(0..<300) + live
        var window = TranscriptWindow()

        window.messagesChanged(from: live, to: restored)

        #expect(window.rendered(restored).count == TranscriptWindow.pageSize)
        #expect(window.rendered(restored).last?.id == "live")
    }

    @Test
    func firstLoadAndReplacedTranscriptStayOnePage() {
        let history = messages(0..<300)
        let otherSession = (0..<200).map { message("other\($0)") }
        var window = TranscriptWindow()

        window.messagesChanged(from: [], to: history)
        #expect(window.tailCount == TranscriptWindow.pageSize)

        window.messagesChanged(from: history, to: otherSession)
        #expect(window.tailCount == TranscriptWindow.pageSize)
    }

    @Test
    func loadEarlierAddsAPage() {
        let history = messages(0..<300)
        var window = TranscriptWindow()

        window.loadEarlier()

        #expect(window.rendered(history).count == 2 * TranscriptWindow.pageSize)
    }

    @Test
    func revealExtendsTheWindowDownToTheMessage() {
        let history = messages(0..<300)
        var window = TranscriptWindow()

        window.reveal(index: 10, in: history)
        #expect(window.rendered(history).first?.id == "m10")

        // Revealing an already rendered message never shrinks the window.
        window.reveal(index: 250, in: history)
        #expect(window.rendered(history).first?.id == "m10")
    }
}

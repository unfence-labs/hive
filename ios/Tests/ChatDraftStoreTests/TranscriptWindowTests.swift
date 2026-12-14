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

    private func messages(_ range: ClosedRange<Int>) -> [ChatMessage] {
        range.map { message("m\($0)") }
    }

    @Test
    func unpinnedWindowRendersTheLastPage() {
        let window = TranscriptWindow()

        #expect(window.rendered(messages(1...120)).first?.id == "m71")
        #expect(window.startIndex(in: messages(1...10)) == 0)
        #expect(window.rendered([]).isEmpty)
    }

    @Test
    func largeDeltaBehindAStaleSnapshotStaysOnePage() {
        let window = TranscriptWindow()

        #expect(window.rendered(messages(1...500)).count == TranscriptWindow.pageSize)
    }

    @Test
    func pinnedWindowKeepsItsRowsWhenHistoryFillsAGapAboveALiveMessage() {
        let beforeFetch = messages(1...120) + [message("m141")]
        let afterFetch = messages(1...141)
        var window = TranscriptWindow()
        window.pin(in: beforeFetch)
        let firstRendered = window.rendered(beforeFetch).first?.id

        #expect(window.rendered(afterFetch).first?.id == firstRendered)
        #expect(window.rendered(afterFetch).last?.id == "m141")
    }

    @Test
    func pinnedStartMissingFromTheTranscriptFallsBackToTheLastPage() {
        var window = TranscriptWindow()
        window.pin(in: messages(1...120))
        let otherSession = (1...200).map { message("other\($0)") }

        #expect(window.rendered(otherSession).first?.id == "other151")

        window.pin(in: otherSession)
        #expect(window.startId == "other151")
    }

    @Test
    func loadEarlierAddsAPageAndStopsAtTheFirstMessage() {
        let history = messages(1...120)
        var window = TranscriptWindow()

        window.loadEarlier(in: history)
        #expect(window.rendered(history).first?.id == "m21")

        window.loadEarlier(in: history)
        #expect(window.rendered(history).first?.id == "m1")
    }

    @Test
    func revealExtendsTheWindowUpToTheMessage() {
        let history = messages(1...300)
        var window = TranscriptWindow()

        window.reveal(index: 10, in: history)
        #expect(window.rendered(history).first?.id == "m11")

        // Revealing an already rendered message never shrinks the window.
        window.reveal(index: 250, in: history)
        #expect(window.rendered(history).first?.id == "m11")
    }

    @Test
    func revealingTheFirstRenderedMessageKeepsItThroughAnAppend() {
        let history = messages(1...120)
        var window = TranscriptWindow()

        window.reveal(index: 70, in: history)

        #expect(window.rendered(history + [message("m121")]).first?.id == "m71")
    }
}

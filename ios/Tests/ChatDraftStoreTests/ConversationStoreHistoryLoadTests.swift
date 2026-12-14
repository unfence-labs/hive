import Foundation
import Testing
@testable import HiveMobileStoresCore

struct ConversationStoreHistoryLoadTests {
    private func message(_ id: String, content: String? = nil) -> ChatMessage {
        ChatMessage(
            id: id,
            sessionId: "session-1",
            role: .user,
            content: content ?? "Message \(id)",
            images: nil,
            toolCalls: nil,
            timestamp: "2026-01-01T00:00:00.000Z",
            cancelled: nil,
            durationMs: nil
        )
    }

    @MainActor
    private func seededStore() -> ConversationStore {
        let store = ConversationStore(streamFlushInterval: nil)
        store.setFocusedSessionId("session-1")
        store.applyFetchedHistory([message("m1"), message("m2")], for: "session-1")
        return store
    }

    @Test @MainActor
    func openingRestoresBeforeRequestingHistoryAndClosingStopsRefreshes() {
        let store = seededStore()
        store.prepareSessionSwitch("session-2")
        var requests: [String] = []
        store.openSession("session-1") { id in
            #expect(store.messages.map(\.id) == ["m1", "m2"])
            #expect(!store.isLoadingHistory(for: id))
            requests.append(id)
        }
        store.closeSession("session-1")
        store.invalidateHistories(refreshVisible: true)
        #expect(requests == ["session-1"])
        #expect(!store.isChatVisible)
    }

    @Test @MainActor
    func liveEchoInvalidatesTheOlderResponseAndRequestsACatchUp() async {
        let store = seededStore()
        var refreshes = 0
        store.onHistoryRefreshNeeded = { _ in refreshes += 1 }
        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { _ in
            store.handle(.userMessage(message: self.message("echo")))
            return [self.message("older")]
        }
        #expect(refreshes == 1)
        #expect(store.messages.map(\.id) == ["m1", "m2", "echo"])
        #expect(!store.isRefreshingHistory(for: "session-1"))
        await store.loadHistoryIfNeeded(for: "session-1") { since in
            #expect(since == "m2")
            return [self.message("older"), self.message("echo")]
        }
        #expect(store.messages.map(\.id) == ["m1", "m2", "older", "echo"])
    }

    @Test @MainActor
    func staleSwitchBackDisplaysHistoryBeforeRefreshFinishes() async {
        let store = seededStore()
        store.prepareSessionSwitch("session-2")
        #expect(store.isLoadingHistory(for: "session-2"))
        store.invalidateHistories(refreshVisible: false)
        store.prepareSessionSwitch("session-1")

        #expect(!store.isLoadingHistory(for: "session-1"))
        #expect(store.isLoadingHistory(for: "session-2"))
        await store.loadHistoryIfNeeded(for: "session-1") { since in
            #expect(since == "m2")
            #expect(!store.isLoadingHistory(for: "session-1"))
            #expect(store.isRefreshingHistory(for: "session-1"))
            #expect(store.messages.map(\.id) == ["m1", "m2"])
            return [self.message("m3")]
        }
        #expect(store.messages.last?.id == "m3")
    }

    @Test @MainActor
    func emptyHistoryIsDifferentFromMissingHistory() async {
        let store = ConversationStore()
        store.prepareSessionSwitch("session-1")
        #expect(store.isLoadingHistory(for: "session-1"))
        await store.loadHistoryIfNeeded(for: "session-1") { _ in [] }
        store.prepareSessionSwitch("session-2")
        #expect(store.isLoadingHistory(for: "session-2"))
        store.prepareSessionSwitch("session-1")
        #expect(!store.isLoadingHistory(for: "session-1"))
        #expect(store.messages.isEmpty)
    }

    @Test @MainActor
    func unchangedTailKeepsLocalSendsAndSkipsHistoryDerivation() async {
        let store = seededStore()
        let id = store.appendOptimisticUserMessage(content: "local", images: nil, options: nil, sessionId: "session-1")
        store.markSendFailed(id)
        store.invalidateHistories(refreshVisible: false)
        let runs = store.historyDerivationRunCount
        await store.loadHistoryIfNeeded(for: "session-1") { _ in [] }
        #expect(store.historyDerivationRunCount == runs)
        #expect(store.messages.last?.id == id)
        #expect(store.sendState(for: id) == .failed)
        #expect(store.isHistoryFresh("session-1", within: 300))
    }

    @Test @MainActor
    func simultaneousLoadsShareOneRequest() async {
        let store = seededStore()
        var fetches = 0
        let fetch: @MainActor (String?) async throws -> [ChatMessage] = { _ in
            fetches += 1
            await Task.yield()
            return [self.message("m3")]
        }
        async let first: Void = store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0, fetch: fetch)
        async let second: Void = store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0, fetch: fetch)
        _ = await (first, second)
        #expect(fetches == 1)
        #expect(store.messages.map(\.id) == ["m1", "m2", "m3"])
    }

    @Test @MainActor
    func lateResultCannotOverwriteAnotherSession() async {
        let store = seededStore()
        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { _ in
            store.prepareSessionSwitch("session-2")
            return [self.message("m3")]
        }
        #expect(store.messages.isEmpty)
        #expect(store.isLoadingHistory(for: "session-2"))
        #expect(store.lastServerMessageId(for: "session-1") == "m2")
    }

    @Test @MainActor
    func backgroundCompletionExpiresOnlyThatSessionWithoutFetching() {
        let store = seededStore()
        store.prepareSessionSwitch("session-2")
        store.applyFetchedHistory([], for: "session-2")
        store.onHistoryRefreshNeeded = { _ in Issue.record("Background completion requested a fetch") }
        store.handle(.done(sessionId: "session-1", durationMs: nil, inputTokens: nil, outputTokens: nil,
                           contextUsedTokens: nil, contextWindowTokens: nil, pendingToolName: nil))
        #expect(!store.isHistoryFresh("session-1", within: 300))
        #expect(store.isHistoryFresh("session-2", within: 300))
    }

    @Test @MainActor
    func freshCacheSkipsFetch() async {
        let store = seededStore()
        var fetchCount = 0

        await store.loadHistoryIfNeeded(for: "session-1") { _ in
            fetchCount += 1
            return []
        }

        #expect(fetchCount == 0)
        #expect(store.messages.map(\.id) == ["m1", "m2"])
    }

    @Test @MainActor
    func staleTailGoesIncrementalAndMerges() async {
        let store = seededStore()
        var seenSince: [String?] = []

        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { since in
            seenSince.append(since)
            return [self.message("m3")]
        }

        #expect(seenSince == ["m2"])
        #expect(store.messages.map(\.id) == ["m1", "m2", "m3"])
        #expect(store.cachedMessages(for: "session-1")?.map(\.id) == ["m1", "m2", "m3"])
        #expect(store.lastServerMessageId(for: "session-1") == "m3")
    }

    @Test @MainActor
    func noTailFallsBackToFullFetch() async {
        let store = ConversationStore(streamFlushInterval: nil)
        store.setFocusedSessionId("session-1")
        var seenSince: [String?] = []

        await store.loadHistoryIfNeeded(for: "session-1") { since in
            seenSince.append(since)
            return [self.message("m1"), self.message("m2")]
        }

        #expect(seenSince == [nil])
        #expect(store.messages.map(\.id) == ["m1", "m2"])
    }

    @Test @MainActor
    func overlappingResponseReplacesInsteadOfMerging() async {
        let store = seededStore()

        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { _ in
            [
                self.message("m1", content: "Server m1"),
                self.message("m2"),
                self.message("m3")
            ]
        }

        #expect(store.messages.map(\.id) == ["m1", "m2", "m3"])
        #expect(store.messages.first?.content == "Server m1")
    }

    @Test @MainActor
    func crossClientInvalidationForcesRefetch() async {
        let store = seededStore()
        store.handle(.done(
            sessionId: "session-1",
            durationMs: nil,
            inputTokens: nil,
            outputTokens: nil,
            contextUsedTokens: nil,
            contextWindowTokens: nil,
            pendingToolName: nil
        ))
        var seenSince: [String?] = []

        await store.loadHistoryIfNeeded(for: "session-1") { since in
            seenSince.append(since)
            return [self.message("m3")]
        }

        #expect(seenSince == ["m2"])
        #expect(store.messages.map(\.id) == ["m1", "m2", "m3"])
    }

    @Test @MainActor
    func staleTokenDiscardsResult() async {
        let store = seededStore()

        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { _ in
            store.bumpHistoryToken(for: "session-1")
            return [self.message("m3")]
        }

        #expect(store.messages.map(\.id) == ["m1", "m2"])
        #expect(store.lastServerMessageId(for: "session-1") == "m2")
    }

    @Test @MainActor
    func fetchFailureLeavesStateIntactAndRetrySucceeds() async {
        struct FetchError: Error {}
        let store = seededStore()
        var fetchCount = 0

        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { _ in
            fetchCount += 1
            throw FetchError()
        }

        #expect(fetchCount == 1)
        #expect(store.messages.map(\.id) == ["m1", "m2"])
        #expect(store.lastServerMessageId(for: "session-1") == "m2")
        #expect(!store.isLoadingHistory(for: "session-1"))
        #expect(!store.isRefreshingHistory(for: "session-1"))
        #expect(store.historyLoadFailed(for: "session-1"))

        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { since in
            fetchCount += 1
            #expect(since == "m2")
            return [self.message("m3")]
        }

        #expect(fetchCount == 2)
        #expect(store.messages.map(\.id) == ["m1", "m2", "m3"])
    }

    @Test @MainActor
    func doneDuringInFlightFetchDiscardsStaleResponse() async {
        let store = seededStore()

        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { _ in
            store.handle(.done(
                sessionId: "session-1",
                durationMs: nil,
                inputTokens: nil,
                outputTokens: nil,
                contextUsedTokens: nil,
                contextWindowTokens: nil,
                pendingToolName: nil
            ))
            return [self.message("m3")]
        }

        #expect(store.messages.map(\.id) == ["m1", "m2"])
        #expect(store.lastServerMessageId(for: "session-1") == "m2")

        var seenSince: [String?] = []
        var fetchCount = 0
        await store.loadHistoryIfNeeded(for: "session-1") { since in
            fetchCount += 1
            seenSince.append(since)
            return [self.message("m3"), self.message("m4")]
        }

        #expect(fetchCount == 1)
        #expect(seenSince == ["m2"])
        #expect(store.messages.map(\.id) == ["m1", "m2", "m3", "m4"])
    }

    @Test @MainActor
    func legacyHistoryFrameDuringInFlightFetchWins() async {
        let store = seededStore()

        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { _ in
            store.handle(.history(
                messages: [self.message("m1"), self.message("m2"), self.message("m3")],
                sessionId: "session-1"
            ))
            return [self.message("m3")]
        }

        #expect(store.messages.map(\.id) == ["m1", "m2", "m3"])
    }
}

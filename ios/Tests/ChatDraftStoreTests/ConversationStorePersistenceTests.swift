import Foundation
import Testing
@testable import HiveMobileStoresCore

struct ConversationStorePersistenceTests {
    private let cache = ConversationHistoryDiskCache(
        root: FileManager.default.temporaryDirectory
            .appendingPathComponent("store-history-\(UUID().uuidString)", isDirectory: true),
        scope: "host-3000"
    )

    private func message(_ id: String, role: MessageRole = .user, toolCalls: [ToolCall]? = nil) -> ChatMessage {
        ChatMessage(
            id: id, sessionId: "session-1", role: role, content: "Message \(id)",
            images: nil, toolCalls: toolCalls,
            timestamp: "2026-01-01T00:00:00.000Z", cancelled: nil, durationMs: nil
        )
    }

    @MainActor
    private func makeStore() -> ConversationStore {
        ConversationStore(streamFlushInterval: nil, workspaceId: "ws-1", historyCache: cache)
    }

    /// A store for a fresh app launch, with `history` saved by a previous one.
    @MainActor
    private func relaunchedStore(savedHistory history: [ChatMessage]) -> ConversationStore {
        let previous = makeStore()
        previous.setFocusedSessionId("session-1")
        previous.applyFetchedHistory(history, for: "session-1")
        let store = makeStore()
        store.setFocusedSessionId("session-1")
        return store
    }

    /// Starts restoring session-1 and returns once its disk read has finished
    /// but before the restore applies it; `gate` releases the result.
    @MainActor
    private func restoreHeldOpen(_ store: ConversationStore, by gate: RequestGate) async -> Task<Bool, Never> {
        let load = store.loadSnapshot
        store.loadSnapshot = { sessionId in
            let snapshot = await load(sessionId)
            try? await gate.wait()
            return snapshot
        }
        let restore = Task { await store.restoreCachedHistory(for: "session-1") }
        await gate.entered()
        return restore
    }

    @Test @MainActor
    func relaunchShowsSavedHistoryThenFetchesOnlyTheDelta() async {
        let store = relaunchedStore(savedHistory: [message("m1"), message("m2")])

        let restored = await store.restoreCachedHistory(for: "session-1")
        #expect(restored)
        #expect(store.messages.map(\.id) == ["m1", "m2"])

        var seenSince: [String?] = []
        await store.loadHistoryIfNeeded(for: "session-1") { since in
            seenSince.append(since)
            return [self.message("m3")]
        }

        #expect(seenSince == ["m2"])
        #expect(store.messages.map(\.id) == ["m1", "m2", "m3"])
        #expect(await cache.load(workspaceId: "ws-1", sessionId: "session-1")?.map(\.id) == ["m1", "m2", "m3"])
    }

    @Test @MainActor
    func emptyDeltaDoesNotRewriteTheSnapshot() async {
        let store = relaunchedStore(savedHistory: [message("m1")])
        _ = await store.restoreCachedHistory(for: "session-1")
        // Removing the file makes any rewrite observable.
        cache.remove(workspaceId: "ws-1", sessionId: "session-1")

        await store.loadHistoryIfNeeded(for: "session-1") { _ in [] }
        #expect(await cache.load(workspaceId: "ws-1", sessionId: "session-1") == nil)

        await store.loadHistoryIfNeeded(for: "session-1", freshnessWindow: 0) { _ in [self.message("m2")] }
        #expect(await cache.load(workspaceId: "ws-1", sessionId: "session-1")?.map(\.id) == ["m1", "m2"])
    }

    @Test @MainActor
    func savedHistoryNeverReopensAnsweredQuestions() async {
        let question = ToolCall(id: "q1", name: "AskUserQuestion", input: "{}", output: nil, parentToolUseId: nil)
        let store = relaunchedStore(savedHistory: [message("m1"), message("a1", role: .assistant, toolCalls: [question])])

        _ = await store.restoreCachedHistory(for: "session-1")

        #expect(store.messages.map(\.id) == ["m1", "a1"])
        #expect(store.pendingToolInputs.isEmpty)
    }

    @Test @MainActor
    func memoryCopyWinsOverTheDisk() async {
        let store = makeStore()
        store.setFocusedSessionId("session-1")
        store.applyFetchedHistory([message("m1")], for: "session-1")
        cache.save([message("disk")], workspaceId: "ws-1", sessionId: "session-1")
        store.prepareSessionSwitch("session-2")
        store.prepareSessionSwitch("session-1")

        #expect(await store.restoreCachedHistory(for: "session-1"))
        #expect(store.messages.map(\.id) == ["m1"])
    }

    @Test @MainActor
    func liveMessageBeforeTheReadGoesAfterSavedHistory() async {
        let store = relaunchedStore(savedHistory: [message("m1"), message("m2")])
        store.handle(.userMessage(message: message("live")))

        #expect(await store.restoreCachedHistory(for: "session-1"))
        #expect(store.messages.map(\.id) == ["m1", "m2", "live"])
        #expect(store.lastServerMessageId(for: "session-1") == "m2")
    }

    @Test @MainActor
    func switchingAwayDuringTheReadDropsTheSnapshot() async {
        let store = relaunchedStore(savedHistory: [message("m1")])
        let gate = RequestGate()
        let restore = await restoreHeldOpen(store, by: gate)

        store.prepareSessionSwitch("session-2")
        gate.resume()

        #expect(await restore.value == false)
        #expect(store.cachedMessages(for: "session-1") == nil)
        #expect(store.lastServerMessageId(for: "session-1") == nil)
    }

    @Test @MainActor
    func deletingDuringTheReadDropsTheSnapshot() async {
        let store = relaunchedStore(savedHistory: [message("m1")])
        let gate = RequestGate()
        let restore = await restoreHeldOpen(store, by: gate)

        store.removeSessionState("session-1", fallbackSessionId: nil)
        // The backend broadcasts the stopped session's idle status, which can
        // land after the delete and refocus it.
        store.handle(.status(status: .idle, sessionId: "session-1", streaming: false, streamingStartedAt: nil, lockedProvider: nil))
        gate.resume()

        #expect(await restore.value == false)
        #expect(store.messages.isEmpty)
        #expect(store.lastServerMessageId(for: "session-1") == nil)
    }

    @Test @MainActor
    func liveActivityDuringTheReadKeepsTheSnapshot() async {
        let store = relaunchedStore(savedHistory: [message("m1")])
        let gate = RequestGate()
        let restore = await restoreHeldOpen(store, by: gate)

        // What a confirmed send or a turn ending does.
        store.bumpHistoryToken(for: "session-1")
        gate.resume()

        #expect(await restore.value)
        #expect(store.messages.map(\.id) == ["m1"])
    }

    @Test @MainActor
    func nothingSavedShowsNothing() async {
        let store = makeStore()
        store.setFocusedSessionId("session-1")

        #expect(await store.restoreCachedHistory(for: "session-1") == false)
        #expect(store.messages.isEmpty)
    }

    @Test @MainActor
    func unfocusedSessionIsNotRestored() async {
        let store = relaunchedStore(savedHistory: [message("m1")])
        store.setFocusedSessionId("session-2")

        #expect(await store.restoreCachedHistory(for: "session-1") == false)
        #expect(store.messages.isEmpty)
    }

    @Test @MainActor
    func deletingASessionDropsItsSavedHistory() async {
        let store = makeStore()
        store.setFocusedSessionId("session-1")
        store.applyFetchedHistory([message("m1")], for: "session-1")

        store.removeSessionState("session-1", fallbackSessionId: nil)

        #expect(await cache.load(workspaceId: "ws-1", sessionId: "session-1") == nil)
    }

    @Test @MainActor
    func evictingAWorkspaceDropsItsSavedHistory() async {
        let storeCache = ConversationStoreCache(historyCache: cache)
        let store = storeCache.getOrCreate("ws-1")
        store.setFocusedSessionId("session-1")
        store.applyFetchedHistory([message("m1")], for: "session-1")

        storeCache.evict("ws-1")

        #expect(await cache.load(workspaceId: "ws-1", sessionId: "session-1") == nil)
    }
}

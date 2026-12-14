import Foundation
import Testing
@testable import HiveMobileStoresCore

struct ConversationHistoryDiskCacheTests {
    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("history-cache-\(UUID().uuidString)", isDirectory: true)
    }

    private func message(_ id: String, content: String = "Hello") -> ChatMessage {
        ChatMessage(
            id: id, sessionId: "session-1", role: .user, content: content,
            images: nil, toolCalls: nil,
            timestamp: "2026-01-01T00:00:00.000Z", cancelled: nil, durationMs: nil
        )
    }

    /// Server-shaped history covering every optional field the transcript renders.
    private func serverHistory() throws -> [ChatMessage] {
        let json = """
        [
          {
            "id": "u1", "sessionId": "session-1", "role": "user", "content": "Fix it",
            "timestamp": "2026-01-01T00:00:00.000Z", "clientMessageId": "local-1",
            "images": [{ "name": "shot.png", "mediaType": "image/png", "dataUrl": "data:image/png;base64,AAAA" }],
            "fileMentions": [{ "displayName": "main.ts", "relativePath": "src/main.ts" }]
          },
          {
            "id": "a1", "sessionId": "session-1", "role": "assistant", "content": "Done.",
            "timestamp": "2026-01-01T00:00:05.000Z", "durationMs": 5123.0,
            "inputTokens": 10, "outputTokens": 20, "contextUsedTokens": 30, "contextWindowTokens": 200000,
            "toolCalls": [
              { "id": "t1", "name": "Bash", "input": "{\\"command\\":\\"ls\\"}", "output": "a\\nb", "isError": false },
              { "id": "t2", "name": "Task", "input": "{}", "output": [{ "type": "text", "text": "report" }] }
            ],
            "agentActivities": [
              { "id": "c1", "kind": "command_execution", "command": "ls", "status": "completed", "output": "a", "exitCode": 0 },
              { "id": "f1", "kind": "future_activity" }
            ],
            "reasoningSegments": [{ "id": "r1:0", "headline": "Plan", "body": "Look first" }],
            "reasoningBlocks": [{ "id": "r1", "text": "Look first" }],
            "timeline": [
              { "type": "reasoning", "id": "r1" },
              { "type": "tool", "id": "t1" },
              { "type": "text", "id": "x1", "text": "Done." }
            ]
          }
        ]
        """
        return try JSONDecoder().decode([ChatMessage].self, from: Data(json.utf8))
    }

    @Test
    func roundTripsServerHistory() async throws {
        let cache = ConversationHistoryDiskCache(root: temporaryRoot(), scope: "host-3000")
        let history = try serverHistory()

        cache.save(history, workspaceId: "ws-1", sessionId: "session-1")
        let loaded = await cache.load(workspaceId: "ws-1", sessionId: "session-1")

        #expect(loaded == history)
    }

    @Test
    func missingSnapshotLoadsNil() async {
        let cache = ConversationHistoryDiskCache(root: temporaryRoot(), scope: "host-3000")

        #expect(await cache.load(workspaceId: "ws-1", sessionId: "session-1") == nil)
    }

    @Test
    func unreadableSnapshotIsDropped() async throws {
        let root = temporaryRoot()
        let cache = ConversationHistoryDiskCache(root: root, scope: "host-3000")
        cache.save([message("m1")], workspaceId: "ws-1", sessionId: "session-1")
        _ = await cache.load(workspaceId: "ws-1", sessionId: "session-1")
        let file = root.appendingPathComponent("host-3000/ws-1/session-1.json")
        try Data("{not json".utf8).write(to: file)

        #expect(await cache.load(workspaceId: "ws-1", sessionId: "session-1") == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test
    func removesSessionsAndWorkspaces() async {
        let cache = ConversationHistoryDiskCache(root: temporaryRoot(), scope: "host-3000")
        cache.save([message("m1")], workspaceId: "ws-1", sessionId: "s1")
        cache.save([message("m2")], workspaceId: "ws-1", sessionId: "s2")
        cache.save([message("m3")], workspaceId: "ws-2", sessionId: "s3")

        cache.remove(workspaceId: "ws-1", sessionId: "s1")
        cache.removeWorkspace("ws-2")

        #expect(await cache.load(workspaceId: "ws-1", sessionId: "s1") == nil)
        #expect(await cache.load(workspaceId: "ws-1", sessionId: "s2")?.map(\.id) == ["m2"])
        #expect(await cache.load(workspaceId: "ws-2", sessionId: "s3") == nil)
    }

    @Test
    func trimsLeastRecentlyUsedSnapshotsOverBudget() async throws {
        let root = temporaryRoot()
        let payload = String(repeating: "x", count: 4_000)
        let probe = ConversationHistoryDiskCache(root: root, scope: "probe")
        probe.save([message("m", content: payload)], workspaceId: "ws", sessionId: "s")
        _ = await probe.load(workspaceId: "ws", sessionId: "s")
        let fileSize = try #require(
            try FileManager.default.attributesOfItem(
                atPath: root.appendingPathComponent("probe/ws/s.json").path
            )[.size] as? Int
        )
        // Room for exactly two snapshots.
        let cache = ConversationHistoryDiskCache(root: root, scope: "host-3000", maxBytes: fileSize * 2)

        cache.save([message("a", content: payload)], workspaceId: "ws", sessionId: "a")
        cache.save([message("b", content: payload)], workspaceId: "ws", sessionId: "b")
        _ = await cache.load(workspaceId: "ws", sessionId: "none") // Waits for the writes.
        // a was written before b.
        let now = Date()
        for (id, age) in [("a", 200.0), ("b", 100.0)] {
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-age)],
                ofItemAtPath: root.appendingPathComponent("host-3000/ws/\(id).json").path
            )
        }
        _ = await cache.load(workspaceId: "ws", sessionId: "a") // a is now the most recent
        cache.save([message("c", content: payload)], workspaceId: "ws", sessionId: "c")

        #expect(await cache.load(workspaceId: "ws", sessionId: "b") == nil)
        #expect(await cache.load(workspaceId: "ws", sessionId: "a")?.map(\.id) == ["a"])
        #expect(await cache.load(workspaceId: "ws", sessionId: "c")?.map(\.id) == ["c"])
    }

    @Test
    func emptyHistoryIsNotSaved() async {
        let cache = ConversationHistoryDiskCache(root: temporaryRoot(), scope: "host-3000")

        cache.save([], workspaceId: "ws-1", sessionId: "session-1")

        #expect(await cache.load(workspaceId: "ws-1", sessionId: "session-1") == nil)
    }

    @Test
    func deletesOtherScopes() async {
        let root = temporaryRoot()
        let previous = ConversationHistoryDiskCache(root: root, scope: "old-3000")
        previous.save([message("m1")], workspaceId: "ws-1", sessionId: "s1")
        _ = await previous.load(workspaceId: "ws-1", sessionId: "s1")

        let current = ConversationHistoryDiskCache(root: root, scope: "new-3000")
        _ = await current.load(workspaceId: "ws-1", sessionId: "s1")

        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("old-3000").path))
    }

    @Test
    func idsNeverEscapeTheCacheDirectory() async {
        let root = temporaryRoot()
        let cache = ConversationHistoryDiskCache(root: root, scope: "host-3000")

        cache.save([message("m1")], workspaceId: "..", sessionId: "../../escape")

        #expect(await cache.load(workspaceId: "..", sessionId: "../../escape")?.map(\.id) == ["m1"])
        let scopeDirectory = root.appendingPathComponent("host-3000").standardizedFileURL.path
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { ($0 as? URL)?.standardizedFileURL }
            .filter { $0.pathExtension == "json" } ?? []
        #expect(files.count == 1)
        #expect(files.allSatisfy { $0.path.hasPrefix(scopeDirectory + "/") })
    }
}

import Foundation

/// On-disk snapshot of each session's last server-confirmed history, so a
/// conversation opens instantly even after the app was terminated; the REST
/// `since` fetch then only downloads what changed. Lives in Caches (purgeable,
/// excluded from backups) and is scoped to one server: snapshots of other
/// servers are deleted when the cache is created.
///
/// All file work runs on one serial queue, so writes land in call order and a
/// load always sees the writes issued before it.
final class ConversationHistoryDiskCache: Sendable {
    private let directory: URL
    private let maxBytes: Int
    private let queue = DispatchQueue(label: "hive.conversation-history-cache", qos: .utility)

    convenience init(connection: ServerConnection) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.init(
            root: caches.appendingPathComponent("ConversationHistory/v1", isDirectory: true),
            serverKey: "\(connection.host)-\(connection.port)"
        )
    }

    init(root: URL, serverKey: String, maxBytes: Int = 150 * 1024 * 1024) {
        let directory = root.appendingPathComponent(Self.pathComponent(serverKey), isDirectory: true)
        self.directory = directory
        self.maxBytes = maxBytes
        queue.async {
            let fileManager = FileManager.default
            let servers = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for server in servers where server.lastPathComponent != directory.lastPathComponent {
                try? fileManager.removeItem(at: server)
            }
        }
    }

    func save(_ messages: [ChatMessage], workspaceId: String, sessionId: String) {
        let url = fileURL(workspaceId: workspaceId, sessionId: sessionId)
        queue.async { [self] in
            guard let data = try? JSONEncoder().encode(messages) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            guard (try? data.write(to: url, options: .atomic)) != nil else { return }
            trimToLimit()
        }
    }

    func load(workspaceId: String, sessionId: String) async -> [ChatMessage]? {
        let url = fileURL(workspaceId: workspaceId, sessionId: sessionId)
        return await withCheckedContinuation { continuation in
            queue.async {
                guard let data = try? Data(contentsOf: url) else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let messages = try? JSONDecoder().decode([ChatMessage].self, from: data) else {
                    // Unreadable (e.g. written by an older model shape): drop it.
                    try? FileManager.default.removeItem(at: url)
                    continuation.resume(returning: nil)
                    return
                }
                // Refresh the date trimming uses to evict least recently used first.
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                continuation.resume(returning: messages)
            }
        }
    }

    func remove(workspaceId: String, sessionId: String) {
        let url = fileURL(workspaceId: workspaceId, sessionId: sessionId)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    func removeWorkspace(_ workspaceId: String) {
        let url = directory.appendingPathComponent(Self.pathComponent(workspaceId), isDirectory: true)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    private func fileURL(workspaceId: String, sessionId: String) -> URL {
        directory
            .appendingPathComponent(Self.pathComponent(workspaceId), isDirectory: true)
            .appendingPathComponent(Self.pathComponent(sessionId) + ".json")
    }

    /// Delete the least recently used snapshots until the total fits the budget.
    private func trimToLimit() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys
        ) else { return }

        var files: [(url: URL, size: Int, date: Date)] = []
        var total = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let size = values.fileSize ?? 0
            files.append((url, size, values.contentModificationDate ?? .distantPast))
            total += size
        }
        guard total > maxBytes else { return }

        for file in files.sorted(by: { $0.date < $1.date }) where total > maxBytes {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }

    /// Percent-encode everything but alphanumerics, `-` and `_`, so an id can
    /// never contain a path separator or be `.`/`..`.
    private static func pathComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

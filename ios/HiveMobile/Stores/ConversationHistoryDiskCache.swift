import Foundation

/// On-disk snapshot of each session's last server-confirmed history, so a
/// conversation opens instantly even after the app was terminated; the REST
/// `since` fetch then only downloads what changed. Lives in Caches (purgeable,
/// excluded from backups).
///
/// Scoped to one server and one app version (marketing version and build
/// number): everything else under the root is deleted when the cache is
/// created. A snapshot stays the `since` base for as long as it lives, so one
/// written by an older version must not outlive it (it would decode with newer
/// fields missing).
///
/// All file work, across instances, runs on one serial queue, so writes land
/// in call order, a load always sees the writes issued before it, and a server
/// switch purges whatever the previous cache had already queued.
final class ConversationHistoryDiskCache: Sendable {
    private let directory: URL
    private let maxBytes: Int
    // A conversation open waits on `load`, so the queue runs at user priority.
    private static let queue = DispatchQueue(label: "hive.conversation-history-cache", qos: .userInitiated)

    convenience init(connection: ServerConnection) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        self.init(
            root: caches.appendingPathComponent("ConversationHistory", isDirectory: true),
            scope: "\(version)-\(build)-\(connection.host)-\(connection.port)"
        )
    }

    init(root: URL, scope: String, maxBytes: Int = 150 * 1024 * 1024) {
        let directory = root.appendingPathComponent(Self.pathComponent(scope), isDirectory: true)
        self.directory = directory
        self.maxBytes = maxBytes
        Self.queue.async {
            let fileManager = FileManager.default
            let scopes = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for scope in scopes where scope.lastPathComponent != directory.lastPathComponent {
                try? fileManager.removeItem(at: scope)
            }
        }
    }

    func save(_ messages: [ChatMessage], workspaceId: String, sessionId: String) {
        guard !messages.isEmpty else { return }
        let url = fileURL(workspaceId: workspaceId, sessionId: sessionId)
        Self.queue.async { [self] in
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
            Self.queue.async {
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
        Self.queue.async { try? FileManager.default.removeItem(at: url) }
    }

    func removeWorkspace(_ workspaceId: String) {
        let url = directory.appendingPathComponent(Self.pathComponent(workspaceId), isDirectory: true)
        Self.queue.async { try? FileManager.default.removeItem(at: url) }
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

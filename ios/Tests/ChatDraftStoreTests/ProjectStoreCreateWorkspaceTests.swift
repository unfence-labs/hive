import Foundation
import Testing
@testable import HiveMobileStoresCore

@MainActor
private final class CreateFakeHubConnection: HubConnectionClient {
    func connect() {}
    func cancel() {}
    func forceReconnect() {}
    func send(_ message: HubIncoming) async -> Bool { true }
    func sendSync(_ payload: HubSyncPayload, forceBootstrap: Bool) {}
    func probeLiveness() {}
}

@MainActor
private final class CreateCallRecorder {
    var projectIds: [String] = []
    var sources: [CreateWorkspaceSource?] = []
}

@MainActor
struct ProjectStoreCreateWorkspaceTests {
    private func workspace(id: String, source: WorkspaceSource? = nil) -> Workspace {
        Workspace(
            id: id,
            name: "Workspace \(id)",
            branch: "hive/\(id)",
            status: .idle,
            createdAt: "2026-01-01T00:00:00.000Z",
            activeSessionId: nil,
            projectName: nil,
            defaultBranch: nil,
            source: source
        )
    }

    private func makeStore(
        createWorkspace: @escaping @MainActor (String, CreateWorkspaceSource?) async throws -> Workspace
    ) -> ProjectStore {
        let cache = ConversationStoreCache()
        return ProjectStore(
            storeCache: cache,
            statusMonitor: HubStatusMonitor(storeCache: cache) { _ in CreateFakeHubConnection() },
            fetchProjects: {
                [Project(
                    id: "p1",
                    name: "Project p1",
                    url: nil,
                    createdAt: "2026-01-01T00:00:00.000Z",
                    workspaces: [self.workspace(id: "w1")]
                )]
            },
            fetchPreferences: { .empty },
            createWorkspace: createWorkspace
        )
    }

    private func workspaceIds(_ store: ProjectStore) -> [String] {
        store.projects.first?.workspaces.map(\.id) ?? []
    }

    @Test
    func createFromSourceSendsSourceAndOpensWorkspace() async {
        let recorder = CreateCallRecorder()
        let prSource = WorkspaceSource(
            kind: "pr",
            branch: "feature/dark-mode",
            number: 12,
            title: "Add dark mode",
            url: nil,
            baseBranch: "main",
            crossRepository: false
        )
        let store = makeStore(createWorkspace: { projectId, source in
            recorder.projectIds.append(projectId)
            recorder.sources.append(source)
            return self.workspace(id: "w2", source: prSource)
        })
        await store.refresh()

        let error = await store.createWorkspace(in: "p1", from: .pr(12))

        #expect(error == nil)
        #expect(recorder.projectIds == ["p1"])
        #expect(recorder.sources == [CreateWorkspaceSource.pr(12)])
        #expect(workspaceIds(store) == ["w1", "w2"])
        #expect(store.pendingNavigation?.id == "w2")
        #expect(store.pendingNavigation?.projectId == "p1")
        #expect(store.pendingNavigation?.projectName == "Project p1")
        #expect(store.pendingNavigation?.source?.number == 12)
    }

    @Test
    func plainCreateSendsNoSource() async {
        let recorder = CreateCallRecorder()
        let store = makeStore(createWorkspace: { projectId, source in
            recorder.projectIds.append(projectId)
            recorder.sources.append(source)
            return self.workspace(id: "w2")
        })
        await store.refresh()

        await store.createWorkspace(in: "p1")

        #expect(recorder.sources == [nil])
        #expect(workspaceIds(store) == ["w1", "w2"])
        #expect(store.pendingNavigation?.id == "w2")
    }

    @Test
    func failedCreateFromSourceReturnsServerMessageInsteadOfBanner() async {
        let store = makeStore(createWorkspace: { _, _ in
            throw APIError.httpError(statusCode: 409, message: #"{"error":"Branch is already checked out"}"#)
        })
        await store.refresh()

        let error = await store.createWorkspace(in: "p1", from: .branch("feature/x"))

        #expect(error == "Branch is already checked out")
        #expect(store.errorMessage == nil)
        #expect(workspaceIds(store) == ["w1"])
        #expect(store.pendingNavigation == nil)
    }
}

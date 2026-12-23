import SwiftUI

struct WorkspaceConversationsView: View {
    let workspace: Workspace
    let store: ConversationStore
    @Binding var navigationPath: NavigationPath

    @Environment(ProjectStore.self) private var projectStore

    @State private var scriptsLoadFailed = false
    @State private var pendingScriptAction: ScriptDashboardAction?
    @State private var isPerformingScriptAction = false
    @State private var scriptErrorMessage: String?
    /// Whether the dashboard lists every script, remembered per project.
    @AppStorage private var showsAllScripts: Bool

    private let api = APIClient()

    init(workspace: Workspace, store: ConversationStore, navigationPath: Binding<NavigationPath>) {
        self.workspace = workspace
        self.store = store
        _navigationPath = navigationPath
        _showsAllScripts = AppStorage(
            wrappedValue: false,
            "workspace_scripts_expanded.\(workspace.projectId ?? workspace.id)"
        )
    }

    var body: some View {
        ConversationsSection(
            workspace: workspace,
            store: store,
            navigationPath: $navigationPath,
            onExtraRefresh: loadScripts
        ) {
            WorkspaceDashboardPanel(
                workspace: workspace,
                branchInfo: projectStore.statusMonitor.branchInfo(for: workspace.id),
                diffStats: projectStore.statusMonitor.diffStats(for: workspace.id),
                scriptsResponse: store.scripts,
                liveScriptStatus: projectStore.statusMonitor.scriptStatus(for: workspace.id),
                prStatus: projectStore.statusMonitor.prStatus(for: workspace.id),
                isStreaming: projectStore.statusMonitor.isStreaming(workspace.id),
                hasUnread: projectStore.statusMonitor.hasUnreadSessions(workspace.id),
                scriptsLoadFailed: scriptsLoadFailed,
                expectedScriptCount: scriptCountKey.flatMap { UserDefaults.standard.object(forKey: $0) as? Int },
                showsAllScripts: $showsAllScripts,
                onScriptAction: { action in
                    guard !isPerformingScriptAction else { return }
                    pendingScriptAction = action
                },
                onScriptOpen: { destination in
                    navigationPath.append(destination)
                },
                onDiffTap: { scope in
                    navigationPath.append(WorkspaceDiffDestination(workspace: workspace, scope: scope))
                }
            )
        }
        .navigationDestination(for: ScriptLogDestination.self) { destination in
            ScriptLogView(destination: destination, store: store, navigationPath: $navigationPath)
        }
        .navigationDestination(for: WorkspaceDiffDestination.self) { destination in
            ChangedFilesView(workspace: destination.workspace, scope: destination.scope, navigationPath: $navigationPath)
        }
        .navigationDestination(for: WorkspaceFileDiffDestination.self) { destination in
            WorkspaceFileDiffView(
                workspace: destination.workspace,
                scope: destination.scope,
                paths: destination.paths,
                navigationPath: $navigationPath,
                index: destination.index
            )
        }
        .alert(
            pendingScriptAction?.title ?? "Script Action",
            isPresented: Binding(
                get: { pendingScriptAction != nil },
                set: { if !$0 { pendingScriptAction = nil } }
            ),
            presenting: pendingScriptAction
        ) { action in
            Button(action.confirmTitle, role: action.isDestructive ? .destructive : nil) {
                performScriptAction(action)
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
        .alert("Workspace Error", isPresented: Binding(
            get: { scriptErrorMessage != nil },
            set: { if !$0 { scriptErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            if let scriptErrorMessage {
                Text(scriptErrorMessage)
            }
        }
    }

    /// Script count last seen in this project, persisted so the first visit
    /// after a cold start sizes the loading placeholder. Each workspace reads
    /// its own `hive.json`, so this is an estimate: workspaces of a project
    /// usually share the config, and a mismatch only resizes the block once.
    private var scriptCountKey: String? {
        workspace.projectId.map { "workspace_script_count.\($0)" }
    }

    private func loadScripts() async {
        do {
            let scripts = try await api.fetchWorkspaceScripts(workspaceId: workspace.id)
            store.scripts = scripts
            scriptsLoadFailed = false
            if let scriptCountKey {
                UserDefaults.standard.set(WorkspaceDashboardPanel.scriptCount(in: scripts), forKey: scriptCountKey)
            }
        } catch is CancellationError {
            // View disappeared.
        } catch {
            // Keep the last loaded scripts on screen rather than replacing them
            // with "unavailable".
            scriptsLoadFailed = store.scripts == nil
        }
    }

    private func performScriptAction(_ action: ScriptDashboardAction) {
        guard !isPerformingScriptAction else { return }

        pendingScriptAction = nil
        isPerformingScriptAction = true
        Task {
            defer { isPerformingScriptAction = false }

            do {
                switch action.kind {
                case .start:
                    try await api.startWorkspaceScript(workspaceId: workspace.id, scriptId: action.scriptId)
                case .stop:
                    try await api.stopWorkspaceScript(workspaceId: workspace.id, scriptId: action.scriptId)
                case .restart:
                    try await restartSetup(action)
                }

                scriptErrorMessage = nil
                projectStore.statusMonitor.forceRefresh()
                await loadScripts()
            } catch is CancellationError {
                // View disappeared.
            } catch {
                scriptErrorMessage = error.localizedDescription
                await loadScripts()
            }
        }
    }

    private func restartSetup(_ action: ScriptDashboardAction) async throws {
        do {
            try await api.stopWorkspaceScript(workspaceId: workspace.id, scriptId: action.scriptId)
        } catch APIError.httpError(let statusCode, _) where statusCode == 409 {
            // Nothing was running; starting setup still gives the expected restart action.
        }

        try await api.startWorkspaceScript(workspaceId: workspace.id, scriptId: action.scriptId)
    }
}

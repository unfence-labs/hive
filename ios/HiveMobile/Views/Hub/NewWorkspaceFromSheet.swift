import SwiftUI

/// "New workspace from…" sheet: create a workspace from a pull request, branch,
/// or issue. Mirrors the desktop `NewWorkspaceFromDialog`, scoped to the
/// project whose "+" opened it.
struct NewWorkspaceFromSheet: View {
    @Environment(\.dismiss) private var dismiss
    let project: Project
    let api: APIClient
    /// Creates the workspace and navigates to it; returns the error to show inline.
    let onCreate: (CreateWorkspaceSource) async -> String?
    /// Opens the workspace that already has the picked branch or PR checked out.
    let onOpenWorkspace: (String) -> Void

    @State private var tab: WorkspaceSourceTab = .pulls
    @State private var query = ""
    @State private var pulls: PickerLoadState<[ProjectPullItem]> = .loading
    @State private var branches: PickerLoadState<[ProjectBranchItem]> = .loading
    @State private var issues: PickerLoadState<[ProjectIssueItem]> = .loading
    /// Row being created; the whole sheet is inert while set.
    @State private var creatingRowId: String?
    @State private var errorMessage: String?

    private var isCreating: Bool { creatingRowId != nil }

    private var activeError: String? {
        switch tab {
        case .pulls: pulls.errorMessage
        case .branches: branches.errorMessage
        case .issues: issues.errorMessage
        }
    }

    private var activeIsLoading: Bool {
        switch tab {
        case .pulls: pulls.isLoading
        case .branches: branches.isLoading
        case .issues: issues.isLoading
        }
    }

    /// Rows of the active tab; hidden while it loads or failed, like the desktop picker.
    private var sections: [WorkspaceSourceSection] {
        guard activeError == nil, !activeIsLoading else { return [] }
        return WorkspaceSourcePicker.sections(
            tab: tab,
            query: query,
            pulls: pulls.value ?? [],
            branches: branches.value ?? [],
            issues: issues.value ?? []
        )
    }

    /// Pasting a GitHub PR or issue URL of this project jumps to the matching item.
    private var queryBinding: Binding<String> {
        Binding(
            get: { query },
            set: { value in
                if let reference = WorkspaceSourcePicker.githubReference(in: value, projectURL: project.url) {
                    tab = reference.tab
                    query = reference.query
                } else {
                    query = value
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Source", selection: $tab) {
                    ForEach(WorkspaceSourceTab.allCases) { tab in
                        Text(tab.label).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, HiveSpacing.lg)
                .padding(.vertical, HiveSpacing.sm)

                sourceList
            }
            .disabled(isCreating)
            .searchable(
                text: queryBinding,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(tab.searchPrompt)
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PickerErrorFooter(message: errorMessage)
            }
            .hiveScreenBackground()
            .navigationTitle("New workspace from…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    PickerSheetTitle(title: "New workspace from…", project: project)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isCreating)
                }
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isCreating)
        .animation(.default, value: errorMessage)
        .task { await load() }
    }

    private var sourceList: some View {
        List {
            ForEach(sections) { section in
                if let title = section.title {
                    Section(title) { sourceRows(section.rows) }
                } else {
                    sourceRows(section.rows)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable { await load() }
        .overlay { stateOverlay }
    }

    private func sourceRows(_ rows: [WorkspaceSourceRow]) -> some View {
        ForEach(rows) { row in
            Button {
                activate(row)
            } label: {
                WorkspacePickerRow(
                    glyph: row.glyph,
                    prefix: row.prefix,
                    title: row.label,
                    detail: row.detail,
                    trailing: row.id == creatingRowId ? "Creating…" : nil,
                    isPending: row.id == creatingRowId
                )
            }
            .buttonStyle(.plain)
            .opacity(isCreating && row.id != creatingRowId ? 0.5 : 1)
            .listRowBackground(WhisperColor.appBackground)
        }
    }

    @ViewBuilder
    private var stateOverlay: some View {
        if let activeError {
            ContentUnavailableView {
                Label(tab.loadErrorTitle, systemImage: "exclamationmark.triangle")
            } description: {
                Text(activeError)
            } actions: {
                Button("Retry") { Task { await retry() } }
                    .buttonStyle(.borderedProminent)
            }
        } else if activeIsLoading {
            ListLoadingSkeleton()
                .frame(maxHeight: .infinity, alignment: .top)
        } else if sections.isEmpty {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(tab.emptyTitle, systemImage: tab.glyph.systemImage)
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    // MARK: - Actions

    private func activate(_ row: WorkspaceSourceRow) {
        guard !isCreating else { return }
        if let workspaceId = row.workspaceId {
            onOpenWorkspace(workspaceId)
            dismiss()
            return
        }
        creatingRowId = row.id
        errorMessage = nil
        Task {
            if let error = await onCreate(row.source) {
                creatingRowId = nil
                errorMessage = error
                announcePickerError(error)
            } else {
                dismiss()
            }
        }
    }

    // MARK: - Loading

    /// Fetches the three lists concurrently; each lands as soon as it returns.
    private func load() async {
        async let pullsLoad: Void = loadPulls()
        async let branchesLoad: Void = loadBranches()
        async let issuesLoad: Void = loadIssues()
        _ = await (pullsLoad, branchesLoad, issuesLoad)
    }

    private func retry() async {
        switch tab {
        case .pulls: pulls = .loading
        case .branches: branches = .loading
        case .issues: issues = .loading
        }
        await load()
    }

    private func loadPulls() async {
        do {
            let response = try await api.fetchProjectPulls(projectId: project.id)
            pulls = PickerLoadState(items: response.pulls, error: response.error)
        } catch is CancellationError {
            // Keep the current state.
        } catch {
            pulls = .failed(error.localizedDescription)
        }
    }

    private func loadBranches() async {
        do {
            let response = try await api.fetchProjectBranches(projectId: project.id)
            branches = .loaded(response.branches)
        } catch is CancellationError {
            // Keep the current state.
        } catch {
            branches = .failed(error.localizedDescription)
        }
    }

    private func loadIssues() async {
        do {
            let response = try await api.fetchProjectIssues(projectId: project.id)
            issues = PickerLoadState(items: response.issues, error: response.error)
        } catch is CancellationError {
            // Keep the current state.
        } catch {
            issues = .failed(error.localizedDescription)
        }
    }
}

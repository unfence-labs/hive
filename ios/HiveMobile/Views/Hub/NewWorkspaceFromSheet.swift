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
    let onOpenWorkspace: (String) async -> String?

    @State private var tab: WorkspaceSourceTab = .pulls
    @State private var query = ""
    @State private var pulls: PickerLoadState<[ProjectPullItem]> = .loading
    @State private var branches: PickerLoadState<[ProjectBranchItem]> = .loading
    @State private var issues: PickerLoadState<[ProjectIssueItem]> = .loading
    @State private var pendingRowId: String?
    @State private var errorMessage: String?

    private var isBusy: Bool { pendingRowId != nil }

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
            .searchable(
                text: queryBinding,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(tab.searchPrompt)
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(isBusy)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PickerErrorFooter(message: errorMessage)
            }
            .hiveScreenBackground()
            .navigationTitle("New workspace")
            .navigationSubtitle(Text(HubProjectDisplay.name(for: project).plain))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isBusy)
                }
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isBusy)
        .animation(.default, value: errorMessage)
        .task { await load(.pulls) }
        .task { await load(.branches) }
        .task { await load(.issues) }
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
                    trailing: row.id == pendingRowId ? (row.workspaceId == nil ? "Creating…" : "Opening…") : nil,
                    isPending: row.id == pendingRowId
                )
            }
            .buttonStyle(.plain)
            .opacity(isBusy && row.id != pendingRowId ? 0.5 : 1)
            .listRowInsets(EdgeInsets(top: 5, leading: HiveSpacing.lg, bottom: 5, trailing: HiveSpacing.lg))
            .listRowBackground(WhisperColor.appBackground)
            .listRowSeparator(.hidden)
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
                Button("Retry") { Task { await load(tab) } }
                    .buttonStyle(.borderedProminent)
            }
        } else if activeIsLoading {
            ListLoadingSkeleton()
                .frame(maxHeight: .infinity, alignment: .top)
        } else if sections.isEmpty {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView("No results found", systemImage: "magnifyingglass")
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    // MARK: - Actions

    private func activate(_ row: WorkspaceSourceRow) {
        guard !isBusy else { return }
        pendingRowId = row.id
        errorMessage = nil
        Task {
            let error: String?
            if let workspaceId = row.workspaceId {
                error = await onOpenWorkspace(workspaceId)
            } else {
                error = await onCreate(row.source)
            }
            if let error {
                pendingRowId = nil
                errorMessage = error
                announcePickerError(error)
            } else {
                dismiss()
            }
        }
    }

    // MARK: - Loading

    private func load(_ tab: WorkspaceSourceTab) async {
        do {
            switch tab {
            case .pulls:
                pulls = .loading
                let response = try await api.fetchProjectPulls(projectId: project.id)
                pulls = PickerLoadState(items: response.pulls, error: response.error)
            case .branches:
                branches = .loading
                let response = try await api.fetchProjectBranches(projectId: project.id)
                branches = .loaded(response.branches)
            case .issues:
                issues = .loading
                let response = try await api.fetchProjectIssues(projectId: project.id)
                issues = PickerLoadState(items: response.issues, error: response.error)
            }
        } catch is CancellationError {
            return
        } catch {
            switch tab {
            case .pulls: pulls = .failed(error.localizedDescription)
            case .branches: branches = .failed(error.localizedDescription)
            case .issues: issues = .failed(error.localizedDescription)
            }
        }
    }
}

private extension WorkspaceSourceTab {
    var label: String {
        switch self {
        case .pulls: "Pull requests"
        case .branches: "Branches"
        case .issues: "Issues"
        }
    }

    var searchPrompt: String {
        switch self {
        case .pulls, .issues: "Search by title, number, or author"
        case .branches: "Search branches"
        }
    }

    var loadErrorTitle: String {
        switch self {
        case .pulls: "Couldn't load pull requests"
        case .branches: "Couldn't load branches"
        case .issues: "Couldn't load issues"
        }
    }
}

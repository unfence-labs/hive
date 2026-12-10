import SwiftUI

/// "Restore workspace…" sheet: restore an archived workspace from its kept
/// branch, or delete it for good. Mirrors the desktop `RestoreWorkspaceDialog`,
/// scoped to the project whose "+" opened it.
struct RestoreWorkspaceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let project: Project
    let api: APIClient
    /// Restores the workspace and navigates to it; returns the error to show inline.
    let onRestore: (ArchivedWorkspaceItem) async -> String?

    /// Archive being restored or deleted; the whole sheet is inert while set.
    private struct PendingAction {
        let id: String
        let label: String
    }

    @State private var query = ""
    @State private var archives: PickerLoadState<[ArchivedWorkspaceItem]> = .loading
    @State private var pending: PendingAction?
    @State private var deleteTarget: ArchivedWorkspaceItem?
    @State private var errorMessage: String?

    private var isBusy: Bool { pending != nil }

    private var rows: [ArchivedWorkspaceItem] {
        WorkspaceSourcePicker.archives(archives.value ?? [], matching: query)
    }

    var body: some View {
        NavigationStack {
            archiveList
                .searchable(
                    text: $query,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text("Search archived workspaces")
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(isBusy)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    PickerErrorFooter(message: errorMessage)
                }
                .hiveScreenBackground()
                .navigationTitle("Restore workspace")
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
        .task { await load() }
        .alert(
            "Delete archived workspace?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            presenting: deleteTarget
        ) { item in
            Button("Delete", role: .destructive) {
                delete(item)
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(Self.deleteMessage(item))
        }
    }

    private var archiveList: some View {
        List {
            ForEach(rows) { item in
                archiveRow(item)
                    .opacity(isBusy && pending?.id != item.id ? 0.5 : 1)
                    .listRowInsets(EdgeInsets(top: 5, leading: HiveSpacing.lg, bottom: 5, trailing: HiveSpacing.lg))
                    .listRowBackground(WhisperColor.appBackground)
                    .listRowSeparator(.hidden)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            deleteTarget = item
                        } label: {
                            Image(systemName: "trash")
                                .imageScale(.small)
                        }
                        .tint(WhisperColor.danger)
                        .accessibilityLabel("Delete \(item.name)")
                    }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .overlay { stateOverlay }
    }

    /// Restorable archives are buttons; a "Branch missing" row is plain so it
    /// offers no restore action, while keeping the row's delete swipe.
    @ViewBuilder
    private func archiveRow(_ item: ArchivedWorkspaceItem) -> some View {
        let row = WorkspacePickerRow(
            glyph: WorkspaceSourceGlyph(sourceKind: item.source?.kind),
            prefix: item.source?.number.map { "#\($0)" },
            title: item.name,
            detail: item.branch,
            trailing: trailingLabel(item),
            isPending: pending?.id == item.id,
            isMuted: !item.branchExists
        )
        if item.branchExists {
            Button {
                restore(item)
            } label: {
                row
            }
            .buttonStyle(.plain)
        } else {
            row.accessibilityValue("Restore unavailable")
        }
    }

    @ViewBuilder
    private var stateOverlay: some View {
        switch archives {
        case .loading:
            ListLoadingSkeleton()
                .frame(maxHeight: .infinity, alignment: .top)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't load archived workspaces", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded(let items):
            if items.isEmpty {
                ContentUnavailableView("No archived workspaces", systemImage: "archivebox")
            } else if rows.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    private func trailingLabel(_ item: ArchivedWorkspaceItem) -> String? {
        if let pending, pending.id == item.id { return pending.label }
        guard item.branchExists else { return "Branch missing" }
        return AutomationFormatting.relative(item.archivedAt)
    }

    private static func deleteMessage(_ item: ArchivedWorkspaceItem) -> String {
        let message = "\"\(item.name)\" and its conversations will be permanently deleted."
        guard item.deletesBranch else { return message }
        return message + " The branch \"\(item.branch)\" will be removed too."
    }

    // MARK: - Actions

    private func restore(_ item: ArchivedWorkspaceItem) {
        guard !isBusy else { return }
        pending = PendingAction(id: item.id, label: "Restoring…")
        errorMessage = nil
        Task {
            if let error = await onRestore(item) {
                pending = nil
                showError(error)
            } else {
                dismiss()
            }
        }
    }

    private func delete(_ item: ArchivedWorkspaceItem) {
        pending = PendingAction(id: item.id, label: "Deleting…")
        errorMessage = nil
        Task {
            do {
                try await api.deleteArchivedWorkspace(workspaceId: item.id)
                if let items = archives.value {
                    archives = .loaded(items.filter { $0.id != item.id })
                }
            } catch {
                showError(error.localizedDescription)
            }
            pending = nil
        }
    }

    private func showError(_ message: String) {
        errorMessage = message
        announcePickerError(message)
    }

    private func load() async {
        archives = .loading
        do {
            let items = try await api.fetchArchivedWorkspaces(projectId: project.id)
            archives = .loaded(items)
        } catch is CancellationError {
            // Keep the current state.
        } catch {
            archives = .failed(error.localizedDescription)
        }
    }
}

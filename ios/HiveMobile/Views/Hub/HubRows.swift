import SwiftUI

struct HubActivitySummary {
    var streaming = 0
    var unread = 0
    var needsAttention = 0

    var visualState: HubActivityVisualState {
        if streaming > 0 { return .streaming }
        if unread > 0 { return .unread }
        return .idle
    }
}

enum HubActivityVisualState {
    case streaming
    case unread
    case idle
}

struct HubFolderHeader: View {
    let title: String
    let projectCount: Int
    let workspaceCount: Int
    let isExpanded: Bool
    let activity: HubActivitySummary
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: HiveSpacing.sm) {
                HubFolderIcon(isExpanded: isExpanded, activityState: activity.visualState)

                Text(title)
                    .font(.headline)
                    .foregroundStyle(WhisperColor.text)
                    .lineLimit(1)

                Spacer(minLength: HiveSpacing.sm)

                Text(workspaceCountLabel(workspaceCount))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(WhisperColor.textMuted)
            }
            .padding(.horizontal, HiveSpacing.md)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(WhisperColor.hubCardFill)
                    .stroke(WhisperColor.hubCardBorder, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(projectCount) projects, \(workspaceCount) workspaces")
    }
}

struct HubProjectRow: View {
    let project: Project
    let activity: HubActivitySummary
    let isCreatingWorkspace: Bool
    let onToggle: () -> Void
    let onAddWorkspace: () -> Void
    let onAddWorkspaceFrom: () -> Void
    let onRestoreWorkspace: () -> Void

    private var displayName: HubProjectDisplayName {
        HubProjectDisplay.name(for: project)
    }

    var body: some View {
        HStack(spacing: HiveSpacing.sm) {
            Button(action: onToggle) {
                HStack(spacing: HiveSpacing.sm) {
                    HubProjectIcon(project: project, activityState: activity.visualState)

                    VStack(alignment: .leading, spacing: 1) {
                        projectTitle

                        Text(workspaceCountLabel(project.workspaces.count))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(WhisperColor.textMuted)
                    }

                    Spacer(minLength: HiveSpacing.sm)
                }
                .frame(maxWidth: .infinity, minHeight: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(displayName.plain)

            // Tap creates right away; touch and hold offers the desktop "+"
            // context menu variants.
            Menu {
                Button("New workspace", systemImage: "plus", action: onAddWorkspace)
                Button("New workspace from…", systemImage: "arrow.triangle.branch", action: onAddWorkspaceFrom)
                Button("Restore workspace…", systemImage: "arrow.uturn.backward", action: onRestoreWorkspace)
            } label: {
                Group {
                    if isCreatingWorkspace {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(WhisperColor.textSecondary)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            } primaryAction: {
                onAddWorkspace()
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuOrder(.fixed)
            // 44pt hit target that lays out as a narrow trailing column, so the
            // glyph lines up with the workspace chevrons below.
            .padding(.vertical, -8)
            .padding(.horizontal, -16)
            .disabled(isCreatingWorkspace)
            .accessibilityLabel("Add workspace to \(displayName.plain)")
            .accessibilityAction(named: "New workspace from…", onAddWorkspaceFrom)
            .accessibilityAction(named: "Restore workspace…", onRestoreWorkspace)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var projectTitle: some View {
        if let owner = displayName.owner {
            Text("\(Text("\(owner)/").foregroundStyle(WhisperColor.textSecondary))\(Text(displayName.repo).foregroundStyle(WhisperColor.text))")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        } else {
            Text(displayName.repo)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WhisperColor.text)
                .lineLimit(1)
        }
    }
}

struct HubWorkspaceRow: View {
    private static let verticalPadding: CGFloat = 6
    private static let statusTopPadding: CGFloat = 3
    private static let statusSize: CGFloat = 14

    /// Vertical center of the status dot from the row top; the Hub tree guide
    /// ends there on the last workspace of a project.
    static let statusCenterY = verticalPadding + statusTopPadding + statusSize / 2

    let workspace: Workspace
    let monitor: HubStatusMonitor

    private var isStreaming: Bool { monitor.isStreaming(workspace.id) }
    private var hasUnread: Bool { monitor.hasUnreadSessions(workspace.id) }
    private var diffStats: DiffStatResponse? { monitor.diffStats(for: workspace.id) }
    private var prStatus: PrStatusResponse? { monitor.prStatus(for: workspace.id) }
    private var isPrStatusLoading: Bool { monitor.isPrStatusLoading(workspace.id) }

    private var diffSummary: HubDiffSummary {
        HubDiffSummary(diffStats: diffStats)
    }

    var body: some View {
        HStack(alignment: .top, spacing: HiveSpacing.sm) {
            // Same width as the project avatar, so the dot sits on the project's
            // tree guide. The background disc cuts the guide around the dot.
            workspaceStatus
                .frame(width: Self.statusSize, height: Self.statusSize)
                .background(WhisperColor.appBackground, in: Circle())
                .frame(width: HubProjectIcon.size)
                .padding(.top, Self.statusTopPadding)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: HiveSpacing.sm) {
                    Text(workspace.branch)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WhisperColor.text)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 0)

                    Text(workspace.name)
                        .font(.caption2)
                        .lineLimit(1)
                        .foregroundStyle(WhisperColor.textMuted)
                }

                HStack(spacing: HiveSpacing.sm) {
                    HubPrBadge(prStatus: prStatus, isLoading: isPrStatusLoading)
                    Spacer(minLength: 0)

                    if diffSummary.hasChanges {
                        HubDiffBadge(
                            additions: diffSummary.additions,
                            deletions: diffSummary.deletions
                        )
                    }
                }
                .font(.caption2)
            }
        }
        .padding(.trailing, 2)
        .padding(.vertical, Self.verticalPadding)
        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var workspaceStatus: some View {
        if isStreaming {
            StreamingDot()
                .accessibilityLabel("Streaming")
        } else if hasUnread {
            UnreadDot()
                .accessibilityLabel("Unread activity")
        } else {
            StatusDot()
                .accessibilityHidden(true)
        }
    }
}

private func workspaceCountLabel(_ count: Int) -> String {
    "\(count) workspace\(count == 1 ? "" : "s")"
}

private struct HubFolderIcon: View {
    let isExpanded: Bool
    let activityState: HubActivityVisualState

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: isExpanded ? "folder.fill" : "folder")
                .font(.subheadline.weight(.semibold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(WhisperColor.textSecondary)
                .frame(width: 20, height: 20)

            HubActivityDot(state: activityState)
                .offset(x: 3, y: -3)
        }
        .frame(width: 20, height: 20)
    }
}

struct HubProjectIcon: View {
    /// Width of the avatar column, shared by the workspace status column so
    /// both center on the project's tree guide.
    static let size: CGFloat = 20

    let project: Project
    let activityState: HubActivityVisualState

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ProjectAvatar(project: project)

            HubActivityDot(state: activityState)
                .offset(x: 3, y: -3)
        }
        .frame(width: Self.size, height: Self.size)
    }
}

private struct HubActivityDot: View {
    let state: HubActivityVisualState

    var body: some View {
        switch state {
        case .streaming:
            StreamingDot(size: 7)
                .accessibilityLabel("Agent is working")
        case .unread:
            UnreadDot(size: 7, shadowRadius: 4)
                .accessibilityLabel("Unread activity")
        case .idle:
            EmptyView()
        }
    }
}

private struct HubDiffBadge: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        HStack(spacing: 5) {
            if additions > 0 {
                Text("+\(additions)")
                    .foregroundStyle(WhisperColor.diffAdded)
            }
            if deletions > 0 {
                Text("-\(deletions)")
                    .foregroundStyle(WhisperColor.diffRemoved)
            }
        }
        .font(.caption2.monospacedDigit().weight(.medium))
    }
}

private struct HubPrBadge: View {
    let prStatus: PrStatusResponse?
    let isLoading: Bool

    var body: some View {
        if let pr = prStatus?.pr {
            let display = HubPrStatusDisplay(pr: pr)
            HStack(spacing: 3) {
                Image(systemName: display.icon)
                Text("#\(pr.number) \(display.label)")
                    .lineLimit(1)
            }
            .foregroundStyle(display.color)
        } else if isLoading {
            Text("Loading")
                .foregroundStyle(WhisperColor.textMuted)
        } else {
            Text("No PR")
                .foregroundStyle(WhisperColor.textMuted)
        }
    }
}
